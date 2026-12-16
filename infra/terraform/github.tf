# CI/CD del repositorio de código de Magento (GitHub Actions) sin llaves de acceso:
# GitHub emite un token OIDC por ejecución y AWS lo cambia por credenciales temporales de este rol.
# El rol solo lo puede asumir la rama var.github_deploy_branch de var.github_repository, y solo
# tiene la política del deployer (lanzar la EC2 de deploy desde su launch template y leer su log).

locals {
  github_enabled = var.compute_enabled && var.github_repository != ""
  # Empresas de GitHub Enterprise con issuer propio: token.actions.githubusercontent.com/<slug>
  github_oidc_url = var.github_enterprise_slug == "" ? "token.actions.githubusercontent.com" : "token.actions.githubusercontent.com/${var.github_enterprise_slug}"
  github_oidc_arn = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:oidc-provider/${local.github_oidc_url}"
  github_org      = split("/", var.github_repository)[0]
  github_repo     = try(split("/", var.github_repository)[1], "")
  # Con IDs (sub personalizado de la organización): repo:<org>@<org-id>/<repo>@<repo-id>:ref:...
  # Los IDs no cambian aunque se renombre o se borre y recree el repositorio con el mismo nombre.
  github_repo_claim = (var.github_owner_id != "" && var.github_repository_id != ""
    ? "${local.github_org}@${var.github_owner_id}/${local.github_repo}@${var.github_repository_id}"
  : var.github_repository)
  github_deploy_sub = "repo:${local.github_repo_claim}:ref:refs/heads/${var.github_deploy_branch}"
}

# Proveedor OIDC de GitHub: uno por cuenta. Si ya existe, create_github_oidc_provider = false.
resource "aws_iam_openid_connect_provider" "github" {
  count          = local.github_enabled && var.create_github_oidc_provider ? 1 : 0
  url            = "https://${local.github_oidc_url}"
  client_id_list = ["sts.amazonaws.com"]
}

data "aws_iam_policy_document" "github_trust" {
  count = local.github_enabled ? 1 : 0
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = [local.github_oidc_arn]
    }
    condition {
      test     = "StringEquals"
      variable = "${local.github_oidc_url}:aud"
      values   = ["sts.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "${local.github_oidc_url}:sub"
      values   = [local.github_deploy_sub]
    }
  }
}

resource "aws_iam_role" "github_deploy" {
  count                = local.github_enabled ? 1 : 0
  name                 = "${local.name}-github-deploy"
  description          = "GitHub Actions (${var.github_repository} @ ${var.github_deploy_branch}) lanza deploys de Magento ${var.environment}"
  assume_role_policy   = data.aws_iam_policy_document.github_trust[0].json
  max_session_duration = 7200 # el deploy puede tardar más de 1 h esperando a la EC2

  depends_on = [aws_iam_openid_connect_provider.github]
}

resource "aws_iam_role_policy_attachment" "github_deploy" {
  count      = local.github_enabled ? 1 : 0
  role       = aws_iam_role.github_deploy[0].name
  policy_arn = aws_iam_policy.deployer[0].arn
}
