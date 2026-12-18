# syntax=docker/dockerfile:1.7@sha256:a57df69d0ea827fb7266491f2813635de6f17269be881f696fbfdf2d83dda33e

# Supply a reviewed postgres:16-alpine reference ending in @sha256:<64 hex>.
# The release process publishes the result and selects it by its own digest in
# compose.yml; Compose never builds this Dockerfile implicitly.
ARG POSTGRES_BASE_IMAGE
FROM ${POSTGRES_BASE_IMAGE}

COPY --chown=70:70 --chmod=0555 postgres-init/10-runtime-role.sh \
  /docker-entrypoint-initdb.d/10-runtime-role.sh
# Create the destination directories separately. Otherwise BuildKit applies the file's 0444 mode
# to newly created ancestors, making the license unreachable by the unprivileged runtime identity.
RUN mkdir -p /usr/share/licenses/systema-ops \
 && chown 70:70 /usr/share/licenses /usr/share/licenses/systema-ops \
 && chmod 0755 /usr/share/licenses /usr/share/licenses/systema-ops
COPY --chown=70:70 --chmod=0444 LICENSE \
  /usr/share/licenses/systema-ops/LICENSE

# Match the postgres account in the Alpine base. Host data directories must be
# prepared as 0700/70:70 before deployment.
USER 70:70
