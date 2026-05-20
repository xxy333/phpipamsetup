 #!/bin/sh
 set -eu
 
 PHP_TMP_CONF=/tmp/php-conf.d
 mkdir -p "$PHP_TMP_CONF"
 rm -f "$PHP_TMP_CONF"/*.ini 2>/dev/null || true
 
 if [ -n "${TZ:-}" ]; then
   printf "[Date]\ndate.timezone=%s\n" "$TZ" > "$PHP_TMP_CONF/91-timezone.ini"
 fi
 
 if [ -n "${PHP_CA_BUNDLE_PATH:-}" ]; then
   if [ ! -r "${PHP_CA_BUNDLE_PATH}" ]; then
     echo "CA bundle is not readable: ${PHP_CA_BUNDLE_PATH}" >&2
     exit 1
   fi
 
   printf "openssl.cafile=%s\ncurl.cainfo=%s\n" \
     "$PHP_CA_BUNDLE_PATH" \
     "$PHP_CA_BUNDLE_PATH" \
     > "$PHP_TMP_CONF/90-ca-bundle.ini"
 fi
 
 DOCROOT=/phpipam/public
 if [ ! -e /phpipam/public/index.php ]; then
   DOCROOT=/phpipam
 fi
 
 exec /usr/sbin/httpd -DFOREGROUND -c "Alias \"${IPAM_BASE:-/}\" \"${DOCROOT}/\""
