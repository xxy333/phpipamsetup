 1. TLS ukončit na OpenShift Route / routeru, ne v Apache uvnitř containeru.
 2. zahodit upstream startup skripty pro web/cron, protože dělají root-only věci.
 3. všechno zapisovatelné přesunout do /tmp nebo PVC.
 4. cron nahradit OpenShift CronJob, ne upstream phpipam-cron daemonem.

1. Co je v upstream image problematické

Z upstreamu jsme si vytáhli tyhle důležité věci:

 - start_apache2 dělá:
  - update-ca-certificates
  - /set_timezone
  - httpd -DFOREGROUND ...
 - set_timezone zapisuje do:
  - /etc/php83/conf.d/99_tz.ini
 - start_crond dělá:
  - update-ca-certificates
  - /set_timezone
  - zapisuje do /etc/crontabs/apache
 - httpd.conf má:
  - Listen 80
  - logy do logs/...
  - ServerRoot /var/www
  - default mutex komentář s /run/apache2
 - README říká:
  - Rootless docker is not supported
  - TLS má být přes reverse proxy / HAProxy
  - v Kubernetes chtějí allowPrivilegeEscalation=true

Takže v OpenShiftu typicky vyplavou tyhle chyby:

┌──────────────────┬───────────────────────────────────────┬──────────────────────────────────────┐
│ Oblast           │ Typická chyba                         │ Proč                                 │
├──────────────────┼───────────────────────────────────────┼──────────────────────────────────────┤
│ SSL v Apache     │ bind :443 denied                      │ container nemá bindovat 443          │
├──────────────────┼───────────────────────────────────────┼──────────────────────────────────────┤
│ PID file         │ /run/apache2/httpd.pid denied         │ rootless UID nemá právo do /run      │
├──────────────────┼───────────────────────────────────────┼──────────────────────────────────────┤
│ CA trust         │ update-ca-certificates fail           │ snaží se zapisovat do /etc/ssl/...   │
├──────────────────┼───────────────────────────────────────┼──────────────────────────────────────┤
│ timezone         │ zápis do /etc/php83/conf.d/...        │ rootless nemá právo do /etc          │
├──────────────────┼───────────────────────────────────────┼──────────────────────────────────────┤
│ cron             │ zápis do /etc/crontabs/apache         │ rootless nemá právo do /etc          │
├──────────────────┼───────────────────────────────────────┼──────────────────────────────────────┤
│ logy/cache/locky │ /var/log, /var/cache, /var/lock       │ běžné root-only cesty                │
├──────────────────┼───────────────────────────────────────┼──────────────────────────────────────┤
│ capabilities     │ ping/SNMP nefungují                   │ NET_RAW / NET_ADMIN často nejdou     │
├──────────────────┼───────────────────────────────────────┼──────────────────────────────────────┤
│ reverse proxy    │ mixed-content / špatné URL            │ chybí IPAM_TRUST_X_FORWARDED=true    │
├──────────────────┼───────────────────────────────────────┼──────────────────────────────────────┤
│ Alpine/OverlayFS │ PEAR/access bug                       │ viz upstream issue #63               │
└──────────────────┴───────────────────────────────────────┴──────────────────────────────────────┘

-----------------------------------------------------------------------------------------------------------------------------------------

2. Doporučená architektura v OpenShiftu

Doporučený tvar nasazení:

 1. Web pod
  - custom image odvozená z phpipam/phpipam-www
  - běží jen na 8080
  - bez ssl.conf
  - vlastní start script
 2. DB pod
  - ideálně image, která je pro OpenShift použitelná
 3. Cron
  - ne upstream phpipam-cron
  - místo toho OpenShift CronJob
 4. Route
  - edge termination
  - backend na service port 8080

Proč ne upstream phpipam-cron: jeho start_crond zapisuje do /etc/crontabs/apache, což je přesně rootless pain. V OpenShiftu je přirozenější použít CronJob.

-----------------------------------------------------------------------------------------------------------------------------------------

3. Hotové soubory

Dockerfile pro web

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

start_web.sh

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

-----------------------------------------------------------------------------------------------------------------------------------------

4. Cron doporučení: použít CronJob, ne phpipam-cron

Místo dlouho běžícího cron podu udělej třeba 3 CronJob workloady:

 - discoveryCheck.php
 - pingCheck.php
 - resolveIPaddresses.php

Např. command:

 /usr/bin/php /phpipam/functions/scripts/discoveryCheck.php

To je v OpenShiftu mnohem čistší než rootless crond.

-----------------------------------------------------------------------------------------------------------------------------------------

5. Co zapnout / nastavit v OpenShiftu

Environment variables pro web

Minimálně:

 env:
   - name: TZ
     value: Europe/Prague
   - name: IPAM_DATABASE_HOST
     value: phpipam-mariadb
   - name: IPAM_DATABASE_NAME
     valueFrom: ...
   - name: IPAM_DATABASE_USER
     valueFrom: ...
   - name: IPAM_DATABASE_PASS
     valueFrom: ...
   - name: IPAM_DATABASE_WEBHOST
     value: "%"
   - name: IPAM_TRUST_X_FORWARDED
     value: "true"
   - name: IPAM_BASE
     value: /
   - name: PHP_CA_BUNDLE_PATH
     value: /etc/pki/custom-ca/ca-bundle.crt

Container port

 ports:
   - containerPort: 8080

Route

 - doporučeně edge termination
 - service targetPort: 8080

Security context

Začni konzervativně:

 securityContext:
   runAsNonRoot: true
   allowPrivilegeEscalation: false

Pozor: pokud chceš plnou funkcionalitu ping/SNMP, můžeš později narazit na potřebu capability/SCC výjimky. Web UI tím ale nemusí být blokované.

-----------------------------------------------------------------------------------------------------------------------------------------

6. CA bundle: jak to řešit správně

Máš 2 oddělené věci:

 1. inbound TLS
  - řeší OpenShift Route
  - to nesouvisí s update-ca-certificates v app containeru
 2. outbound TLS z phpIPAM
  - řešíš přes mountnutý CA bundle a:
   - openssl.cafile
   - curl.cainfo

To je přesně důvod, proč je lepší nevolat update-ca-certificates a místo toho nasměrovat PHP přímo na mountnutý bundle.

-----------------------------------------------------------------------------------------------------------------------------------------

7. Co všechno ještě může nastat a jak to řešit

A. Apache pořád zkouší 443

Symptom: could not bind to address ...:443
Fix: odstranit ssl.conf, TLS jen na Route/routeru.

B. PID file v /run

Symptom: AH00099 could not create /run/apache2/httpd.pid
Fix: PidFile /tmp/httpd.pid

C. mutex/lock problém

Symptom: něco kolem /run/apache2 nebo locků
Fix: Mutex posixsem default

D. logy do filesystému

Symptom: error/access log denied
Fix: logy na:

 - ErrorLog /proc/self/fd/2
 - CustomLog /proc/self/fd/1 combined

E. timezone setup padá

Symptom: zápis do /etc/php83/conf.d/99_tz.ini
Fix: nepoužívat upstream /set_timezone; generovat .ini do /tmp/php-conf.d

F. CA update padá

Symptom: update-ca-certificates, /etc/ssl/certs/bundle... denied
Fix: vůbec to nepouštět; používat PHP_CA_BUNDLE_PATH

G. cron padá na /etc/crontabs

Symptom: permission denied při startu cron image
Fix: nepoužívat upstream cron daemon; dát CronJob

H. mixed content / špatné HTTP odkazy

Symptom: stránka běží přes HTTPS, ale tahá CSS/JS přes HTTP
Fix: IPAM_TRUST_X_FORWARDED=true, Route edge termination, správně nastavený proxy chain

I. IPAM_BASE rozbije alias

Symptom: Alias takes 1-2 arguments
Fix: dávat:

 value: /

ne:

 value: "\"/\""

J. capabilities pro scan/ping

Symptom: discovery/ping/SNMP nefunguje
Fix: buď:

 - povolit potřebné capability/SCC,
 - nebo akceptovat, že v restricted režimu nepoběží všechno

K. PEAR / Alpine / OverlayFS bug

Symptom: phpIPAM hlásí chybějící PEAR support, i když balík je přítomen
Fix: build-time chmod copy-up workaround, který jsem dal do Dockerfile

L. více replik webu

Symptom: session chaos
Fix: pokud budeš škálovat web na víc podů, session storage dej do DB

-----------------------------------------------------------------------------------------------------------------------------------------

8. Co bych dělal přesně v pořadí

 1. Postavit custom web image z výše uvedeného Dockerfile.
 2. Nasadit jen web + DB, bez cronu.
 3. Route nastavit na edge termination.
 4. Ověřit, že web startuje bez:
  - 443
  - /run/apache2/httpd.pid
  - update-ca-certificates
  - zápisů do /etc/...
 5. Teprve potom řešit:
  - CA mount
  - IPAM_TRUST_X_FORWARDED
  - mixed content
 6. Nakonec přidat samostatné CronJobs.
 7. Až úplně nakonec řešit scan/ping/SNMP capabilities.

-----------------------------------------------------------------------------------------------------------------------------------------

9. Krátký závěr

Největší chyba by byla snažit se rozchodit upstream startup skripty v rootless OpenShiftu. Správný směr je:

 - custom web image
 - bez interního SSL
 - bez upstream start scriptu
 - PHP config přes /tmp
 - cron přes OpenShift CronJob
 - TLS na Route

Tohle je robustní varianta; ne jen další jednorázový patch na jednu konkrétní chybu.
