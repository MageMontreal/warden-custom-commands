#!/usr/bin/env bash
[[ ! ${WARDEN_DIR} ]] && >&2 echo -e "\033[31mThis script is not intended to be run directly!\033[0m" && exit 1
assertDockerRunning

SUBCOMMAND_DIR=$(dirname "${BASH_SOURCE[0]}")

source "${SUBCOMMAND_DIR}"/include

if [ ! -f "${WARDEN_ENV_PATH}/app/etc/env.php" ]; then
    cat << EOT > "${WARDEN_ENV_PATH}/app/etc/env.php"
<?php
return [
    'backend' => [
        'frontName' => 'admin'
    ],
    'crypt' => [
        'key' => '00000000000000000000000000000000'
    ],
    'db' => [
        'table_prefix' => '$REMOTE_DB_PREFIX',
        'connection' => [
            'default' => [
                'host' => 'db',
                'dbname' => 'magento',
                'username' => 'magento',
                'password' => 'magento',
                'active' => '1'
            ],
            'indexer' => [
                'host' => 'db',
                'dbname' => 'magento',
                'username' => 'magento',
                'password' => 'magento',
            ],
        ]
    ],
    'resource' => [
        'default_setup' => [
            'connection' => 'default'
        ]
    ],
    'x-frame-options' => 'SAMEORIGIN',
    'MAGE_MODE' => 'developer',
    'session' => [
        'save' => 'files'
    ],
    'cache_types' => [
        'config' => 1,
        'layout' => 1,
        'block_html' => 0,
        'collections' => 1,
        'reflection' => 1,
        'db_ddl' => 1,
        'eav' => 1,
        'customer_notification' => 1,
        'config_integration' => 1,
        'config_integration_api' => 1,
        'full_page' => 0,
        'translate' => 1,
        'config_webservice' => 1,
        'compiled_config' => 1
    ],
    'install' => [
        'date' => 'Sun, 01 Jan 2020 00:00:00 +0000'
    ]
];

EOT
fi
if [[ "$WARDEN_REDIS" -eq "1" ]]; then
    REDIS_SERVICE=redis
elif [[ "$WARDEN_VALKEY" -eq "1" ]]; then
    REDIS_SERVICE=valkey
fi

if [[ -n "${REDIS_SERVICE:-}" ]]; then
    :: Flushing ${REDIS_SERVICE}
    warden "${REDIS_SERVICE}" flushall
fi

:: Importing config
warden env exec php-fpm bin/magento app:config:import --no-interaction || true

if [[ "$WARDEN_VARNISH" -eq "1" ]]; then
    :: Configuring Varnish
    warden env exec php-fpm bin/magento config:set -q --lock-env system/full_page_cache/varnish/backend_host varnish
    warden env exec php-fpm bin/magento config:set -q --lock-env system/full_page_cache/varnish/backend_port 80
    warden env exec php-fpm bin/magento config:set -q --lock-env system/full_page_cache/caching_application 2
    warden env exec php-fpm bin/magento config:set -q --lock-env system/full_page_cache/ttl 604800
    warden env exec php-fpm bin/magento setup:config:set -q --http-cache-hosts=varnish:80
    ::: Done
else
    warden env exec php-fpm bin/magento config:set -q --lock-env system/full_page_cache/caching_application 1
fi

if [[ "$WARDEN_ELASTICSEARCH" -eq "1" ]] || [[ "$WARDEN_OPENSEARCH" -eq "1" ]]; then
    if [[ "$WARDEN_OPENSEARCH" -eq "1" ]]; then
        :: Configuring OpenSearch
        ELASTICSEARCH_HOSTNAME="opensearch"
        ELASTICSEARCH_ENGINE="opensearch"
        MAGENTO_VERSION=$(warden env exec php-fpm bin/magento --version | awk '{print $3}')
        if ! test "$(version "${MAGENTO_VERSION}")" -ge "$(version "2.4.6")"; then
           ELASTICSEARCH_ENGINE="elasticsearch7"
        fi
    else
        :: Configuring ElasticSearch
        ELASTICSEARCH_HOSTNAME="elasticsearch"
        ELASTICSEARCH_ENGINE="elasticsearch7"
    fi

    warden env exec php-fpm bin/magento config:set -q --lock-env catalog/search/engine $ELASTICSEARCH_ENGINE
    warden env exec php-fpm bin/magento config:set -q --lock-env catalog/search/${ELASTICSEARCH_ENGINE}_server_hostname $ELASTICSEARCH_HOSTNAME
    warden env exec php-fpm bin/magento config:set -q --lock-env catalog/search/${ELASTICSEARCH_ENGINE}_server_port 9200
    warden env exec php-fpm bin/magento config:set -q --lock-env catalog/search/${ELASTICSEARCH_ENGINE}_index_prefix magento2
    warden env exec php-fpm bin/magento config:set -q --lock-env catalog/search/${ELASTICSEARCH_ENGINE}_enable_auth 0
    warden env exec php-fpm bin/magento config:set -q --lock-env catalog/search/${ELASTICSEARCH_ENGINE}_server_timeout 15
    ::: Done
fi

if [[ -n "${REDIS_SERVICE:-}" ]]; then
    :: Configuring ${REDIS_SERVICE}
    REDIS_CMD="${REDIS_SERVICE}"
    MAGENTO_VERSION=$(warden env exec php-fpm bin/magento --version | awk '{print $3}')
    # Force Redis for Magento < 2.4.8
    if warden env exec -T php-fpm php -r 'exit(version_compare($argv[1], $argv[2], $argv[3]) ? 0 : 1);' "$MAGENTO_VERSION" 2.4.8 lt; then
        REDIS_CMD=redis
    fi
    warden "${REDIS_SERVICE}" flushall
    warden env exec php-fpm bin/magento setup:config:set -q --cache-backend="${REDIS_CMD}" --cache-backend-"${REDIS_CMD}"-server="${REDIS_SERVICE}" --cache-backend-"${REDIS_CMD}"-db=0 --cache-backend-"${REDIS_CMD}"-port=6379 --no-interaction
    warden env exec php-fpm bin/magento setup:config:set -q --page-cache="${REDIS_CMD}" --page-cache-"${REDIS_CMD}"-server="${REDIS_SERVICE}" --page-cache-"${REDIS_CMD}"-db=1 --page-cache-"${REDIS_CMD}"-port=6379 --no-interaction
    warden env exec php-fpm bin/magento setup:config:set -q --session-save="${REDIS_CMD}" --session-save-"${REDIS_CMD}"-host="${REDIS_SERVICE}" --session-save-"${REDIS_CMD}"-max-concurrency=20 --session-save-"${REDIS_CMD}"-db=2 --session-save-"${REDIS_CMD}"-port=6379 --no-interaction
    ::: Done
fi

:: Upgrading database
warden env exec php-fpm bin/magento setup:upgrade --no-interaction
::: Done

:: Configuring application
if declare -f before_set_config > /dev/null 2>&1; then
  before_set_config
fi
warden db connect -e "UPDATE ${REMOTE_DB_PREFIX}core_config_data SET value = 'https://${APP_DOMAIN}/' WHERE path IN('web/secure/base_url','web/unsecure/base_url','web/unsecure/base_link_url','web/secure/base_link_url')"
warden db connect -e "DELETE FROM ${REMOTE_DB_PREFIX}core_config_data WHERE path IN('web/secure/base_static_url','web/secure/base_media_url','web/unsecure/base_static_url','web/unsecure/base_media_url')"

warden env exec php-fpm bin/magento config:set -q --lock-env web/unsecure/base_url "https://${APP_DOMAIN}/"
warden env exec php-fpm bin/magento config:set -q --lock-env web/secure/base_url "https://${APP_DOMAIN}/"

warden env exec php-fpm bin/magento config:set -q --lock-env web/secure/offloader_header X-Forwarded-Proto || true
warden env exec php-fpm bin/magento config:set -q --lock-env dev/grid/async_indexing 0 || true
warden env exec php-fpm bin/magento config:set -q --lock-env klaviyo_reclaim_general/general/enable 0 || true
warden env exec php-fpm bin/magento config:set -q --lock-env klaviyo_reclaim_webhook/klaviyo_webhooks/using_product_delete_before_webhook 0 || true
warden env exec php-fpm bin/magento config:set -q --lock-env paypal/wpp/sandbox_flag 1 || true
warden env exec php-fpm bin/magento config:set -q --lock-env web/cookie/cookie_domain "${APP_DOMAIN}" || true
warden env exec php-fpm bin/magento config:set -q --lock-env web/cookie/cookie_lifetime 86400 || true
warden env exec php-fpm bin/magento config:set -q --lock-env payment/checkmo/active 1 || true
warden env exec php-fpm bin/magento config:set -q --lock-env payment/stripe_payments/active 0 || true
warden env exec php-fpm bin/magento config:set -q --lock-env payment/stripe_payments_basic/stripe_mode test || true
warden env exec php-fpm bin/magento config:set -q --lock-env admin/captcha/enable 0 || true
warden env exec php-fpm bin/magento config:set -q --lock-env msp_securitysuite_recaptcha/backend/enabled 0 || true
warden env exec php-fpm bin/magento config:set -q --lock-env msp_securitysuite_recaptcha/frontend/enabled 0 || true
warden env exec php-fpm bin/magento config:set -q --lock-env msp_securitysuite_twofactorauth/general/enabled 0 || true
warden env exec php-fpm bin/magento config:set -q --lock-env msp_securitysuite_twofactorauth/google/enabled 0 || true
warden env exec php-fpm bin/magento config:set -q --lock-env msp_securitysuite_twofactorauth/u2fkey/enabled 0 || true
warden env exec php-fpm bin/magento config:set -q --lock-env msp_securitysuite_twofactorauth/duo/enabled 0 || true
warden env exec php-fpm bin/magento config:set -q --lock-env msp_securitysuite_twofactorauth/authy/enabled 0 || true
warden env exec php-fpm bin/magento config:set -q --lock-env recaptcha_frontend/type_recaptcha/public_key '' || true
warden env exec php-fpm bin/magento config:set -q --lock-env recaptcha_frontend/type_recaptcha/private_key '' || true
warden env exec php-fpm bin/magento config:set -q --lock-env recaptcha_frontend/type_invisible/public_key '' || true
warden env exec php-fpm bin/magento config:set -q --lock-env recaptcha_frontend/type_invisible/private_key '' || true
warden env exec php-fpm bin/magento config:set -q --lock-env recaptcha_frontend/type_recaptcha_v3/public_key '' || true
warden env exec php-fpm bin/magento config:set -q --lock-env recaptcha_frontend/type_recaptcha_v3/private_key '' || true
warden env exec php-fpm bin/magento config:set -q --lock-env recaptcha_backend/type_recaptcha/public_key '' || true
warden env exec php-fpm bin/magento config:set -q --lock-env recaptcha_backend/type_recaptcha/private_key '' || true
warden env exec php-fpm bin/magento config:set -q --lock-env recaptcha_backend/type_invisible/public_key '' || true
warden env exec php-fpm bin/magento config:set -q --lock-env recaptcha_backend/type_invisible/private_key '' || true
warden env exec php-fpm bin/magento config:set -q --lock-env recaptcha_backend/type_recaptcha_v3/public_key '' || true
warden env exec php-fpm bin/magento config:set -q --lock-env recaptcha_backend/type_recaptcha_v3/private_key '' || true
warden env exec php-fpm bin/magento config:set -q --lock-env google/analytics/active 0 || true
warden env exec php-fpm bin/magento config:set -q --lock-env google/adwords/active 0 || true
warden env exec php-fpm bin/magento config:set -q --lock-env system/smtp/transport sendmail || true
warden env exec php-fpm bin/magento config:set -q --lock-env smtp/general/enabled 0 || true
warden env exec php-fpm bin/magento config:set -q --lock-env mandrillsmtp/general/active 0 || true
if declare -f after_set_config > /dev/null 2>&1; then
  after_set_config
fi
::: Done

:: Creating admin user
warden env exec php-fpm bin/magento admin:user:create \
    --admin-password=Admin123 \
    --admin-user=magento2docker \
    --admin-firstname=Admin \
    --admin-lastname=Admin \
    --admin-email="magento2docker@warden.test"