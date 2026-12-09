############################################
# Base Stage
############################################
# Digest-pinned (supply-chain): builds are reproducible and every upstream
# rebuild of the tag lands as a reviewable Renovate PR (tag + digest kept
# in sync). Renovate moves this base and Composer's requirement/platform
# together; setup-php tracks the same minor compatibility line.
FROM serversideup/php:8.6.0-frankenphp@sha256:37c8879e929f8c9f2920a7ef5a0d018df6a87bf5cc6abfc33234c1105593f627 AS base

USER root

RUN install-php-extensions bcmath intl

############################################
# Builder Stage (vendor only — JS assets are pre-built on the CI runner,
# so the build needs no .env secret and never bakes one into the image)
############################################
FROM base AS builder

COPY --link composer.json composer.lock ./

RUN composer install \
    --no-dev \
    --no-interaction \
    --no-autoloader \
    --no-ansi \
    --no-scripts \
    --audit

COPY --link . .

RUN composer dump-autoload --classmap-authoritative --no-dev

############################################
# Bun Runtime (the pinned binary is shared by web and SSR)
############################################
FROM oven/bun:1.4-distroless@sha256:3a210956422ad81cf7532e1fc1f2eb9275d6ef4c2337a9d25d530f798e80726a AS bun

############################################
# App Image (also runs SSR via `php artisan inertia:start-ssr --runtime=bun`)
############################################
FROM base AS app

COPY --from=bun /usr/local/bin/bun /usr/local/bin/bun

COPY --link --chown=33:33 --from=builder /var/www/html/vendor ./vendor
COPY --link --chown=33:33 --from=builder /var/www/html/bootstrap/cache ./bootstrap/cache

# The build context already carries public/build (pre-built on the runner).
COPY --link --chown=33:33 . .

RUN mkdir -p \
    storage/logs \
    storage/app/public \
    storage/app/generated-templates \
    storage/framework/cache \
    storage/framework/sessions \
    storage/framework/views \
    bootstrap/cache \
    && chown -R www-data:www-data storage bootstrap/cache

# The serversideup base grants cap_net_bind_service to frankenphp (bind <1024).
# Octane listens on 8000, and the file capability makes execve fail with
# "Operation not permitted" under no_new_privs (PSS restricted,
# allowPrivilegeEscalation: false). A plain cp does not preserve xattrs,
# which strips the capability without needing libcap2-bin.
RUN cp /usr/local/bin/frankenphp /tmp/frankenphp \
    && mv /tmp/frankenphp /usr/local/bin/frankenphp

USER www-data
