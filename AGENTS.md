# AGENTS.md

## Verification Gate
Every change must pass the verification gate before completion:
```bash
python -m pytest -q tests && node --check static/app.js && node --check static/sw.js && sh -n ops/lunch-backup installer/build.sh installer/setup-head.sh deploy/build.sh deploy/rehearse.sh deploy/lunch.initd
```
CI (`.github/workflows/ci.yml`) runs the same commands on every pull request and on every push to `main`. Never skip or loosen a test to make the gate pass.

Install what the gate needs with `pip install -r requirements-dev.txt`. Node.js is only used for the syntax check.

## Vendored Files
Do not edit vendored files under:
- `static/leaflet/*`
- `static/fonts/*`

## Contribution Guidelines
- Update `README.md` when user-facing workflows or endpoints change.
- Add or update tests under `tests/` for any new behavior or bug fix.
- Public repository hygiene: never add secrets, tokens, personal names, or real addresses, hostnames, or domains.
- Shell scripts are POSIX `sh` for Alpine (busybox), and services are OpenRC.
- Private fields must never appear in public `/api/*` responses:
  - `private_notes`, `added_by`, and `geo_tried` on places (`PRIVATE_PLACE` in `app.py`).
  - `added_by` on items (`PRIVATE_ITEM`) and on photos.
  - `visits` ("We went") on a place, and closed places as a whole.
- Read routes are registered twice by `two_ways()` in `app.py`: `/api/...` with `private=False`, and `/admin/api/...` with `private=True` for editors. A new field that is not meant for the public belongs in the private branch, with a test that the public shape does not carry it.
- `/feed/visits` is private and answers only to its bearer token. It is not part of the public API.

## Deployment
- `deploy/` is what [ha-deploy](https://github.com/SDNick484/ha-deploy)'s release mode needs to deploy every green merge to `main` (its `docs/contract.md` is the format):
  - `app.toml`: the manifest (service user, packages, data directories, build command, init script).
  - `build.sh`: the unprivileged build of one release. It copies `app.py`, `static`, and `ops` into `$HADEPLOY_OUT`. There is no venv, and it must not write `COMMIT`.
  - `lunch.initd`: the OpenRC script, used by the installer and by the deployer. It runs from `/opt/lunch/current` when that exists and from `/opt/lunch` otherwise.
  - `rehearse.sh`: the CI `release` job. It runs a real adopt, deploy, and rollback in an Alpine container, and tests the committed `HEAD`.
- The manifest is public: no addresses, hostnames, or secrets in it. Host-specific values belong in the deploy host's registry.
- A new file or directory the app needs at run time must be added to `deploy/build.sh` and to `installer/build.sh`. A new Alpine package must be added to `apk_packages` in `deploy/app.toml` and to the `apk add` in `installer/setup-head.sh`. A new setting must be added to the `export` line of `deploy/lunch.initd` and to the installer's `add_setting` list.
- `/healthz` must keep reporting `commit` (the first line of `COMMIT` beside `app.py`), with no login: the deployer rolls back a release that does not report its own commit.

## PR Conventions
- Open PRs against `main`.
- Include `Closes #<N>` on the first line of the PR description.
