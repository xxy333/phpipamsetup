 FROM phpipam/phpipam-www:latest
 
 USER root
 
 RUN set -eux; \
     rm -f /etc/apache2/conf.d/ssl.conf; \
     sed -ri \
       -e 's/^Listen 80$/Listen 8080/' \
       -e 's#^ErrorLog .*#ErrorLog /proc/self/fd/2#' \
       -e 's#^CustomLog .* combined#CustomLog /proc/self/fd/1 combined#' \
       /etc/apache2/httpd.conf; \
     printf '%s\n' \
       'ServerName localhost' \
       'PidFile /tmp/httpd.pid' \
       'Mutex posixsem default' \
       > /etc/apache2/conf.d/99-openshift.conf; \
     chmod 755 /usr /usr/share /usr/share/php83 || true; \
     chmod 644 /usr/share/php83/PEAR.php || true; \
     chgrp -R 0 /phpipam /var/www /tmp; \
     chmod -R g=u /phpipam /var/www /tmp
 
 ENV PHP_INI_SCAN_DIR=/etc/php83/conf.d:/tmp/php-conf.d
 
 COPY start_web.sh /usr/local/bin/start_web.sh
 RUN chmod 0755 /usr/local/bin/start_web.sh
 
 EXPOSE 8080
 
 CMD ["/usr/local/bin/start_web.sh"]
