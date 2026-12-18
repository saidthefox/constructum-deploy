# constructum-deploy

**Names.** This repository is `constructum-deploy`, one of the `constructum-*` repositories of Systema Constructum (the
application is `constructum`). It was developed privately as `systema-deploy` and started here afresh on 2026-12-14
with one commit; a commit id older than that day, where a document cites one, belongs to that private history
and cannot be looked up here. Running pieces keep their `systema-*` names: containers, images, services and
package names.

The Systema Constructum deployment package, split with its history from the homelab Docker
repository on 2026-09-25. The package itself lives under `systema/`, exactly as before: the stack
release manifest validator, `tools/verify-systema.sh` and the stack tests address it as
`<ops root>/systema/...`, so this repository's root is the ops root they expect. Start with
[`systema/README.md`](systema/README.md).

The homelab's private Compose overlay, and the two `*-private-overlay.sh` checks that exercise
it, remain in the private Docker repository; they are not part of this package. So does the
tooling written for that one machine (binary-pin refresh, a LAN-address wait for Docker, and a
record-activity alert), which the private repository kept under `host/`.
