FROM debian:trixie-slim

ENV LANG=en_US.UTF-8
ENV LANGUAGE=en_US:en

ARG TZ=Europe/Zurich
ENV TZ=${TZ}

# Update repositories & install additional packages
# Custom Apache2 repo not feasible: libapache2-mod-shib requires Debian's Apache2 binary compatibility
RUN apt-get update && apt-get install -y \
    apache2 \
    curl \
    supervisor \
    ca-certificates \
    locales \
    tzdata \
    libapache2-mod-shib \
    shibboleth-sp-common \
    shibboleth-sp-utils \
    && apt-get clean \
    && rm -rf /var/lib/apt/lists/*

# Generate and set locale
RUN echo "en_US.UTF-8 UTF-8" > /etc/locale.gen && \
    locale-gen en_US.UTF-8 && \
    update-locale LANG=en_US.UTF-8

# Set timezone
RUN ln -snf /usr/share/zoneinfo/$TZ /etc/localtime && echo $TZ > /etc/timezone

# Enable Apache modules (proxy for reverse proxy mode)
RUN a2enmod rewrite ssl shib remoteip proxy proxy_http proxy_fcgi headers

# Limit Apache version disclosure
RUN printf '%s\n' \
    'ServerTokens Prod' \
    'ServerSignature Off' \
    >> /etc/apache2/apache2.conf

# Configure RemoteIP for proxy support
RUN { \
    echo RemoteIPHeader X-Real-IP ; \
    echo RemoteIPTrustedProxy 10.0.0.0/8 ; \
    echo RemoteIPTrustedProxy 172.16.0.0/12 ; \
    echo RemoteIPTrustedProxy 192.168.0.0/16 ; \
    } > /etc/apache2/conf-available/remoteip.conf; \
    a2enconf remoteip

# SWITCH publishes configuration files per major.minor Shibboleth SP release.
RUN set -eu; \
    package_version=$(dpkg-query -W -f='${source:Version}' shibboleth-sp-utils); \
    switch_version=$(printf '%s\n' "$package_version" | sed -nE 's/^([0-9]+:)?([0-9]+\.[0-9]+)([.+~-].*)?$/\2/p'); \
    if [ -z "$switch_version" ]; then \
        echo "Cannot determine the SWITCH template version from shibboleth-sp-utils version '$package_version'" >&2; \
        exit 1; \
    fi; \
    echo "Downloading SWITCH templates for Shibboleth SP $switch_version (installed package source version: $package_version)"; \
    switch_config_url="https://help.switch.ch/aai/docs/shibboleth/SWITCH/$switch_version/sp/deployment/download/customize.php"; \
    curl --fail --silent --show-error --output /etc/shibboleth/shibboleth2.xml \
        "$switch_config_url/shibboleth2.xml?osType=nonwindows&hostname=__HOSTNAME__&targetURL=__TARGET_URL__&keyPath=%2Fvar%2Flib%2Fshibboleth%2Fsp-key.pem&certPath=%2Fvar%2Flib%2Fshibboleth%2Fsp-cert.pem&federation=SWITCHaai&supportEmail=__CONTACT__&wayfURL=https%3A%2F%2Fwayf.switch.ch%2FSWITCHaai%2FWAYF&metadataURL=http%3A%2F%2Fmetadata.aai.switch.ch%2Fmetadata.switchaai%2Bidp.xml&metadataFile=metadata.switchaai%2Bidp.xml&eduIDEntityID=https%3A%2F%2Feduid.ch%2Fidp%2Fshibboleth&hide=windows-only,metadataattributespart1,metadataattributespart2,eduid-only,interfederation,"; \
    curl --fail --silent --show-error --output /etc/shibboleth/attribute-map.xml \
        "$switch_config_url/attribute-map.xml?osType=nonwindows&hide=eduid-only,"; \
    curl --fail --silent --show-error --output /etc/shibboleth/attribute-policy.xml \
        "$switch_config_url/attribute-policy.xml?osType=nonwindows&hide="; \
    # Reject HTML error pages returned with HTTP 200.
    if ! grep -Eq '^[[:space:]]*<SPConfig([[:space:]>]|$)' /etc/shibboleth/shibboleth2.xml \
        || ! grep -Eq '^[[:space:]]*<Attributes([[:space:]>]|$)' /etc/shibboleth/attribute-map.xml \
        || ! grep -Eq '^[[:space:]]*<AttributeFilterPolicyGroup([[:space:]>]|$)' /etc/shibboleth/attribute-policy.xml; then \
        echo "Unexpected content in SWITCH configuration for Shibboleth SP $switch_version" >&2; \
        exit 1; \
    fi

RUN curl --output /etc/shibboleth/SWITCHaaiRootCA.crt.pem \
    https://ca.aai.switch.ch/SWITCHaaiRootCA.crt.pem

# Set handlerSSL to false in Shibboleth configuration file
# https://shibboleth.atlassian.net/wiki/spaces/SHIB2/pages/2577072242/SPReverseProxy
RUN sed -i "s|handlerSSL=\"true\"|handlerSSL=\"false\"|g" "/etc/shibboleth/shibboleth2.xml"

# Create non-root user for running services
RUN groupadd -r dockeruser --gid=1000 && \
    useradd -r -g dockeruser --uid=1000 --home-dir=/var/www/html --shell=/sbin/nologin dockeruser

# Create directories and adjust ownership
RUN mkdir -p /var/lib/shibboleth/ /run/shibboleth/ /run/supervisor/ /etc/apache2/vhost.d/ /var/log/supervisor/ && \
    chown -R dockeruser:dockeruser \
        /etc/apache2/sites-available/ \
        /etc/apache2/vhost.d/ \
        /etc/shibboleth/ \
        /run/shibboleth/ \
        /run/supervisor/ \
        /var/cache/shibboleth/ \
        /var/lib/shibboleth/ \
        /var/log/apache2/ \
        /var/log/shibboleth/ \
        /var/log/supervisor/ \
        /var/run/apache2/ \
        /var/www/html

# Send the logs to the container output.
# Must come after the chown above, which would follow these symlinks.
RUN ln -sf /dev/stdout /var/log/shibboleth/shibd.log && \
    ln -sf /dev/stdout /var/log/shibboleth/transaction.log && \
    ln -sf /dev/stdout /var/log/apache2/access.log && \
    ln -sf /dev/stdout /var/log/apache2/other_vhosts_access.log && \
    ln -sf /dev/stderr /var/log/apache2/error.log

# Copy configuration files
COPY --chown=dockeruser:dockeruser config/vhost.conf /etc/apache2/sites-available/000-default.conf
COPY --chown=dockeruser:dockeruser config/security-headers.conf /etc/apache2/vhost.d/security-headers.conf
COPY config/supervisord.conf /etc/supervisor/conf.d/supervisord.conf
COPY config/native.logger /etc/shibboleth/native.logger

# Copy the entrypoint script
COPY --chmod=755 scripts/entrypoint.sh /usr/local/bin/docker-entrypoint.sh

WORKDIR /var/www/html

EXPOSE 8080

USER dockeruser

ENTRYPOINT ["/usr/local/bin/docker-entrypoint.sh"]
CMD ["/usr/bin/supervisord", "-c", "/etc/supervisor/conf.d/supervisord.conf"]
