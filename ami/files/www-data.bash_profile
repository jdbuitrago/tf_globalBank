# Sesión de www-data (SSM Session Manager entra como este usuario)
umask 0002
export PATH="/var/www/current/bin:/usr/local/bin:/usr/bin:/bin"
export HOME=/var/www
export COMPOSER_HOME=/var/www/.composer
cd /var/www/current 2>/dev/null || cd /var/www
alias magento='php /var/www/current/bin/magento'
PS1='\u@magento-$(cat /etc/magento.env 2>/dev/null | sed -n "s/^MAGENTO_ENV=//p"):\w\$ '
