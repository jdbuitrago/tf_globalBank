data "aws_iam_policy_document" "ec2_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

locals {
  roles            = toset(["web", "deploy", "varnish", "packer"])
  param_arn_prefix = "arn:aws:ssm:${var.aws_region}:${data.aws_caller_identity.current.account_id}:parameter${local.ssm_prefix}"
}

resource "aws_iam_role" "this" {
  for_each           = local.roles
  name               = "${local.name}-${each.key}"
  assume_role_policy = data.aws_iam_policy_document.ec2_assume.json
}

resource "aws_iam_instance_profile" "this" {
  for_each = local.roles
  name     = "${local.name}-${each.key}"
  role     = aws_iam_role.this[each.key].name
}

resource "aws_iam_role_policy_attachment" "ssm_core" {
  for_each   = local.roles
  role       = aws_iam_role.this[each.key].name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_role_policy_attachment" "cw_agent" {
  for_each   = local.roles
  role       = aws_iam_role.this[each.key].name
  policy_arn = "arn:aws:iam::aws:policy/CloudWatchAgentServerPolicy"
}

# ---------- Web: leer artefactos y parámetros; completar el lifecycle hook ----------
data "aws_iam_policy_document" "web" {
  statement {
    sid       = "ReadArtifacts"
    actions   = ["s3:GetObject", "s3:ListBucket"]
    resources = [aws_s3_bucket.artifacts.arn, "${aws_s3_bucket.artifacts.arn}/*"]
  }
  statement {
    sid       = "ReadParams"
    actions   = ["ssm:GetParameter", "ssm:GetParameters", "ssm:GetParametersByPath"]
    resources = ["${local.param_arn_prefix}/*"]
  }
  # Migración: solo la media del ambiente anterior (s3 sync → EFS). Los dumps de base no.
  statement {
    sid       = "ReadMigrationMedia"
    actions   = ["s3:GetObject"]
    resources = ["${aws_s3_bucket.backups.arn}/migracion/media/*"]
  }
  statement {
    sid       = "ListMigrationMedia"
    actions   = ["s3:ListBucket"]
    resources = [aws_s3_bucket.backups.arn]
    condition {
      test     = "StringLike"
      variable = "s3:prefix"
      values   = ["migracion/media/", "migracion/media/*"]
    }
  }
  statement {
    sid       = "LifecycleHook"
    actions   = ["autoscaling:CompleteLifecycleAction", "autoscaling:RecordLifecycleActionHeartbeat"]
    resources = ["arn:aws:autoscaling:${var.aws_region}:${data.aws_caller_identity.current.account_id}:autoScalingGroup:*:autoScalingGroupName/${local.name}-web"]
  }
}

resource "aws_iam_role_policy" "web" {
  name   = "magento-web"
  role   = aws_iam_role.this["web"].id
  policy = data.aws_iam_policy_document.web.json
}

# ---------- Deploy: lo anterior + escribir artefactos/parámetros, mandar comandos al ASG, Packer ----------
data "aws_iam_policy_document" "deploy" {
  source_policy_documents = [data.aws_iam_policy_document.web.json]

  statement {
    sid       = "WriteArtifactsAndBackups"
    actions   = ["s3:PutObject", "s3:GetObject", "s3:ListBucket"]
    resources = [aws_s3_bucket.artifacts.arn, "${aws_s3_bucket.artifacts.arn}/*", aws_s3_bucket.backups.arn, "${aws_s3_bucket.backups.arn}/*"]
  }
  statement {
    sid       = "ReleaseRetention" # marca releases viejas para el lifecycle (no puede borrarlas)
    actions   = ["s3:PutObjectTagging", "s3:GetObjectTagging"]
    resources = ["${aws_s3_bucket.artifacts.arn}/releases/*"]
  }
  statement {
    sid       = "ReadSecrets"
    actions   = ["secretsmanager:GetSecretValue"]
    resources = [aws_secretsmanager_secret.app.arn, aws_secretsmanager_secret.build.arn]
  }
  statement {
    sid       = "SendCommandToVarnish"
    actions   = ["ssm:SendCommand"]
    resources = ["arn:aws:ec2:${var.aws_region}:${data.aws_caller_identity.current.account_id}:instance/*"]
    condition {
      test     = "StringEquals"
      variable = "aws:ResourceTag/Role"
      values   = ["varnish"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:ResourceTag/Environment"
      values   = [var.environment]
    }
  }
  statement {
    sid       = "WriteParams"
    actions   = ["ssm:PutParameter"]
    resources = ["${local.param_arn_prefix}/*"]
  }
  statement {
    sid     = "SendCommandToWeb"
    actions = ["ssm:SendCommand"]
    resources = [
      "arn:aws:ec2:${var.aws_region}:${data.aws_caller_identity.current.account_id}:instance/*",
    ]
    condition {
      test     = "StringEquals"
      variable = "aws:ResourceTag/aws:autoscaling:groupName"
      values   = ["${local.name}-web"]
    }
  }
  statement {
    sid     = "SendCommandDocument"
    actions = ["ssm:SendCommand"]
    resources = [
      "arn:aws:ssm:${var.aws_region}:${data.aws_caller_identity.current.account_id}:document/${local.name}-switch-release",
      "arn:aws:ssm:${var.aws_region}:${data.aws_caller_identity.current.account_id}:document/${local.name}-varnish-vcl",
    ]
  }
  statement {
    sid       = "CommandStatus"
    actions   = ["ssm:ListCommandInvocations", "ssm:ListCommands", "ssm:GetCommandInvocation"]
    resources = ["*"]
  }
  statement {
    sid       = "InstanceRefresh"
    actions   = ["autoscaling:StartInstanceRefresh"]
    resources = ["arn:aws:autoscaling:${var.aws_region}:${data.aws_caller_identity.current.account_id}:autoScalingGroup:*:autoScalingGroupName/${local.name}-web"]
  }
  statement {
    sid       = "DescribeAsg"
    actions   = ["autoscaling:DescribeInstanceRefreshes", "autoscaling:DescribeAutoScalingGroups"]
    resources = ["*"]
  }

  # ---------- Packer (hornear la AMI desde la EC2 de deploy) ----------
  # Solo puede crear, detener y terminar instancias/volúmenes con el tag PackerBuild = <ambiente>.
  # Packer debe usar: run_tags y run_volume_tags { PackerBuild = "magento-<env>" },
  # iam_instance_profile = magento-<env>-packer, security_group_id = SG magento-<env>-packer,
  # ssh_interface = "session_manager". Ver README.
  statement {
    sid       = "PackerDescribe"
    actions   = ["ec2:Describe*"]
    resources = ["*"]
  }
  statement {
    sid       = "PackerKeyPair"
    actions   = ["ec2:CreateKeyPair", "ec2:DeleteKeyPair"]
    resources = ["arn:aws:ec2:${var.aws_region}:${data.aws_caller_identity.current.account_id}:key-pair/packer_*"]
  }
  statement {
    sid     = "PackerRunInstancesShared"
    actions = ["ec2:RunInstances"]
    resources = [
      "arn:aws:ec2:${var.aws_region}::image/*",
      "arn:aws:ec2:${var.aws_region}:${data.aws_caller_identity.current.account_id}:image/*",
      "arn:aws:ec2:${var.aws_region}:${data.aws_caller_identity.current.account_id}:subnet/*",
      "arn:aws:ec2:${var.aws_region}:${data.aws_caller_identity.current.account_id}:network-interface/*",
      "arn:aws:ec2:${var.aws_region}:${data.aws_caller_identity.current.account_id}:key-pair/packer_*",
      aws_security_group.packer.arn,
    ]
  }
  statement {
    sid     = "PackerRunInstancesTagged"
    actions = ["ec2:RunInstances"]
    resources = [
      "arn:aws:ec2:${var.aws_region}:${data.aws_caller_identity.current.account_id}:instance/*",
      "arn:aws:ec2:${var.aws_region}:${data.aws_caller_identity.current.account_id}:volume/*",
    ]
    condition {
      test     = "StringEquals"
      variable = "aws:RequestTag/PackerBuild"
      values   = [local.name]
    }
  }
  statement {
    sid     = "PackerTagOnLaunch"
    actions = ["ec2:CreateTags"]
    resources = [
      "arn:aws:ec2:${var.aws_region}:${data.aws_caller_identity.current.account_id}:instance/*",
      "arn:aws:ec2:${var.aws_region}:${data.aws_caller_identity.current.account_id}:volume/*",
    ]
    condition {
      test     = "StringEquals"
      variable = "ec2:CreateAction"
      values   = ["RunInstances"]
    }
  }
  statement {
    sid       = "PackerManageOwnInstance"
    actions   = ["ec2:StopInstances", "ec2:TerminateInstances", "ec2:ModifyInstanceAttribute", "ec2:CreateImage"]
    resources = ["arn:aws:ec2:${var.aws_region}:${data.aws_caller_identity.current.account_id}:instance/*"]
    condition {
      test     = "StringEquals"
      variable = "aws:ResourceTag/PackerBuild"
      values   = [local.name]
    }
  }
  statement {
    sid     = "PackerCreateAndTagImage"
    actions = ["ec2:CreateImage", "ec2:CreateTags"]
    resources = [
      "arn:aws:ec2:${var.aws_region}::image/*",
      "arn:aws:ec2:${var.aws_region}:${data.aws_caller_identity.current.account_id}:image/*",
      "arn:aws:ec2:${var.aws_region}::snapshot/*",
      "arn:aws:ec2:${var.aws_region}:${data.aws_caller_identity.current.account_id}:snapshot/*",
    ]
  }
  statement {
    sid       = "PackerPassRole"
    actions   = ["iam:PassRole"]
    resources = [aws_iam_role.this["packer"].arn]
    condition {
      test     = "StringEquals"
      variable = "iam:PassedToService"
      values   = ["ec2.amazonaws.com"]
    }
  }
  statement {
    sid       = "PackerSessionManager"
    actions   = ["ssm:StartSession"]
    resources = ["arn:aws:ec2:${var.aws_region}:${data.aws_caller_identity.current.account_id}:instance/*"]
    condition {
      test     = "StringEquals"
      variable = "ssm:resourceTag/PackerBuild"
      values   = [local.name]
    }
  }
  statement {
    sid       = "PackerSessionDocument"
    actions   = ["ssm:StartSession"]
    resources = ["arn:aws:ssm:${var.aws_region}::document/AWS-StartPortForwardingSession"]
  }
  statement {
    sid       = "PackerEndSession"
    actions   = ["ssm:TerminateSession", "ssm:ResumeSession"]
    resources = ["arn:aws:ssm:${var.aws_region}:${data.aws_caller_identity.current.account_id}:session/$${aws:userid}-*"]
  }
}

resource "aws_iam_role_policy" "deploy" {
  name   = "magento-deploy"
  role   = aws_iam_role.this["deploy"].id
  policy = data.aws_iam_policy_document.deploy.json
}

# ---------- Varnish: leer el VCL de cada release y los parámetros ----------
data "aws_iam_policy_document" "varnish" {
  statement {
    sid       = "ReadVcl"
    actions   = ["s3:GetObject"]
    resources = ["${aws_s3_bucket.artifacts.arn}/vcl/*"]
  }
  statement {
    sid       = "ReadParams"
    actions   = ["ssm:GetParameter"]
    resources = ["${local.param_arn_prefix}/*"]
  }
}

resource "aws_iam_role_policy" "varnish" {
  name   = "magento-varnish"
  role   = aws_iam_role.this["varnish"].id
  policy = data.aws_iam_policy_document.varnish.json
}

# ---------- Operadores: entrar a las instancias por SSM solo como www-data ----------
data "aws_iam_policy_document" "operator" {
  statement {
    sid       = "SessionOnMagentoInstances"
    actions   = ["ssm:StartSession"]
    resources = ["arn:aws:ec2:${var.aws_region}:${data.aws_caller_identity.current.account_id}:instance/*"]
    condition {
      test     = "StringEquals"
      variable = "ssm:resourceTag/Project"
      values   = ["magento"]
    }
    condition {
      test     = "StringEquals"
      variable = "ssm:resourceTag/Environment"
      values   = [var.environment]
    }
    condition {
      test     = "BoolIfExists"
      variable = "ssm:SessionDocumentAccessCheck"
      values   = ["true"]
    }
  }
  statement {
    sid       = "OnlyWwwDataDocument"
    actions   = ["ssm:StartSession"]
    resources = [aws_ssm_document.session.arn]
  }
  statement {
    sid       = "OwnSessions"
    actions   = ["ssm:TerminateSession", "ssm:ResumeSession"]
    resources = ["arn:aws:ssm:${var.aws_region}:${data.aws_caller_identity.current.account_id}:session/$${aws:userid}-*"]
  }
  statement {
    sid       = "Describe"
    actions   = ["ssm:DescribeInstanceInformation", "ssm:DescribeSessions", "ec2:DescribeInstances", "autoscaling:DescribeAutoScalingGroups"]
    resources = ["*"]
  }
}

resource "aws_iam_policy" "operator" {
  name        = "${local.name}-operator"
  description = "Sesiones SSM en Magento ${var.environment} como www-data (documento ${local.name}-session)"
  policy      = data.aws_iam_policy_document.operator.json
}

resource "aws_iam_role_policy_attachment" "operator" {
  for_each   = toset(var.operator_role_names)
  role       = each.value
  policy_arn = aws_iam_policy.operator.arn
}

# ---------- Deployer: el CI del repositorio de Magento lanza deploys (scripts/deploy.sh) ----------
# Solo puede lanzar la EC2 de deploy tal como la define su launch template (no puede cambiar AMI, rol, red ni tipo).
data "aws_iam_policy_document" "deployer" {
  count = local.compute

  statement {
    sid       = "RunDeployFromLaunchTemplate"
    actions   = ["ec2:RunInstances"]
    resources = ["*"]
    condition {
      test     = "ArnLike"
      variable = "ec2:LaunchTemplate"
      values   = [aws_launch_template.deploy[0].arn]
    }
    condition {
      test     = "Bool"
      variable = "ec2:IsLaunchTemplateResource"
      values   = ["true"]
    }
  }
  statement {
    sid       = "LaunchTemplateItself"
    actions   = ["ec2:RunInstances"]
    resources = [aws_launch_template.deploy[0].arn]
  }
  statement {
    sid       = "TagOnLaunch"
    actions   = ["ec2:CreateTags"]
    resources = ["arn:aws:ec2:${var.aws_region}:${data.aws_caller_identity.current.account_id}:*/*"]
    condition {
      test     = "StringEquals"
      variable = "ec2:CreateAction"
      values   = ["RunInstances"]
    }
  }
  statement {
    sid       = "PassDeployRole"
    actions   = ["iam:PassRole"]
    resources = [aws_iam_role.this["deploy"].arn]
    condition {
      test     = "StringEquals"
      variable = "iam:PassedToService"
      values   = ["ec2.amazonaws.com"]
    }
  }
  statement {
    sid     = "DeployParams"
    actions = ["ssm:GetParameter", "ssm:PutParameter"]
    resources = [
      "${local.param_arn_prefix}/deploy_ref",
      "${local.param_arn_prefix}/last_deploy_status",
      "${local.param_arn_prefix}/artifact_bucket",
    ]
  }
  statement {
    # El launch template usa image_id = resolve:ssm:/magento/<env>/ami_id: RunInstances lo lee con
    # los permisos de quien lanza
    sid       = "ResolveAmiParameter"
    actions   = ["ssm:GetParameters"]
    resources = ["${local.param_arn_prefix}/ami_id"]
  }
  statement {
    sid       = "UploadSource"
    actions   = ["s3:PutObject"]
    resources = ["${aws_s3_bucket.artifacts.arn}/source/*"]
  }
  statement {
    sid       = "WatchDeploy"
    actions   = ["ec2:DescribeInstances", "ec2:DescribeLaunchTemplates", "ec2:DescribeLaunchTemplateVersions"]
    resources = ["*"]
  }
  statement {
    sid       = "ReadDeployLog"
    actions   = ["logs:FilterLogEvents", "logs:GetLogEvents", "logs:DescribeLogStreams", "logs:StartLiveTail"]
    resources = [aws_cloudwatch_log_group.this["deploy"].arn, "${aws_cloudwatch_log_group.this["deploy"].arn}:*"]
  }
}

resource "aws_iam_policy" "deployer" {
  count       = local.compute
  name        = "${local.name}-deployer"
  description = "Lanzar deploys de Magento ${var.environment} desde el CI del repositorio de código"
  policy      = data.aws_iam_policy_document.deployer[0].json
}

resource "aws_iam_role_policy_attachment" "deployer" {
  for_each   = var.compute_enabled ? toset(var.deployer_role_names) : toset([])
  role       = each.value
  policy_arn = aws_iam_policy.deployer[0].arn
}
