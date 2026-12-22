# mempool-deb

Build and publish native (Docker-free) Debian packages of [mempool](https://github.com/mempool/mempool)
from any branch, tag or commit of a mempool repository (by default the `main`
branch of [rupsdbb/mempool](https://github.com/rupsdbb/mempool)), for your own APT repository.

```sh
cp config.env.example config.env && $EDITOR config.env    # once: set MAINTAINER
./build-mempool-deb.sh --check                            # preflight (first run installs build tools)
./build-mempool-deb.sh                                    # build SOURCE_REF (main)
./publish-mempool-deb.sh --init --url file:///srv/apt/mempool \
    ~/mempool-deb-build/out/mempool*_*.deb                # first time: creates the repository
sudo cp /srv/apt/mempool/mempool.sources /etc/apt/sources.list.d/   # this machine as a client
sudo apt update && sudo apt install mempool
```

Later: build again when the branch has moved, publish the new packages without `--init`, then
`sudo apt upgrade` on the clients (see [Releasing a new version](#releasing-a-new-version)).

One build makes two packages:

| Package | Architecture | Contents |
|---|---|---|
| `mempool` | amd64 / arm64 (the build machine's) | the backend under `/opt/mempool/backend` with its own Node.js (from `.nvmrc`) and mempool's Rust block-template module (`rust/gbt`); `mempool.service` (user `mempool`, port 8999); its database in MariaDB |
| `mempool-frontend` | all | the web interface (Angular, every language) under `/opt/mempool/frontend` and its nginx site, which passes `/api` and the WebSocket to the backend; `mempool-nginx` writes the site: plain HTTP on port 4080 (`FRONTEND_PORT`) after installation, HTTPS with a certificate from your own CA (`setup-tls`, optional renewal timer) |

`apt install mempool` installs both (`mempool` recommends the `mempool-frontend` of the same
commit), MariaDB, nginx and jq. The frontend is architecture-independent, so an arm64 machine
only has to build the backend (see [Both architectures](#both-architectures-amd64-and-arm64)).

## Requirements

- Debian 12 (bookworm) or 13 (trixie) on **amd64 or arm64**. Build on the oldest Debian
  release your clients run: the backend package depends on the build machine's library
  versions (glibc, libstdc++). `DIST` (default: the build machine's release) names the
  repository's suite.
- 2+ CPUs and 4 GB RAM or more (the frontend's Angular build of all languages is the peak),
  and about 12 GB free for the workspace (1.6 GB after a first build).
- Unprivileged user namespaces (`unshare -rn`, enabled by default on Debian): the backend's
  smoke test runs in a network namespace with only loopback.
- A user with working `sudo` (both scripts install missing tools with `apt-get`; publishing
  writes the repository with `sudo install`).
- Network access to GitHub (the source, the mining pool logos and promo video the frontend
  build downloads), nodejs.org, static.rust-lang.org, crates.io and registry.npmjs.org.
- To serve the repository to other machines: a web server for `/srv/apt` (not set up by this
  kit). A single machine can use `--url file:///srv/apt/mempool`.

Clients need nothing beyond Debian and this repository.

## build-mempool-deb.sh

`build-mempool-deb.sh [REF] [--check] [--only backend|frontend] [--revision N] [--message TEXT]
[--workspace DIR] [--no-lintian] [--clean] [--accept-upstream] [--prune N]`

`REF` is a branch, a tag or a full commit hash of `SOURCE_URL` (default `SOURCE_REF`). A branch
or tag is resolved to its commit first; the build is of that commit.

Everything the packages contain is derived from the source at that commit:

| Pinned by the source | Read from | Verified by |
|---|---|---|
| Node.js | `.nvmrc` (exact version) | SHA-256 from that release's `SHASUMS256.txt` on nodejs.org |
| Rust (to build `rust/gbt`) | `rust/gbt/rust-toolchain` (a channel, e.g. 1.84 = newest 1.84.x) | SHA-256 from static.rust-lang.org's channel manifest |
| npm packages | `backend/package-lock.json` (`npm ci`), `frontend/package-lock.json` (`npm install`, as upstream's Dockerfile: the lock file is not always complete; what npm adds is kept as `/usr/share/doc/mempool-frontend/package-lock.diff.gz`) | the lock files' integrity hashes |
| Rust crates | `rust/gbt/Cargo.lock` (`cargo fetch --locked`) | the lock file's checksums |
| database schema version | `currentVersion` in `backend/src/api/database-migration.ts` | used by the packages' upgrade checks |

Not pinned: the mining pool logos and promo video that mempool's own frontend build downloads
from GitHub (`sync-assets.js`). Their checksums go into the package
(`/usr/share/doc/mempool-frontend/ASSETS-SHA256SUMS`) and the `.buildinfo` file. The copies
from the last frontend build are kept in `cache/assets/` and put in place before the next one;
`sync-assets.js` compares each with GitHub's hash and downloads only what changed.
Delete `cache/assets/` to download them all again. A file put there by hand is used the same
way (it is downloaded again if its hash differs from GitHub's).

The backend is built as `docker/backend/Dockerfile` does (`npm ci --omit=dev --omit=optional`,
whose preinstall script builds `rust/gbt` with napi, then `npm run package`), the frontend as
`docker/frontend/Dockerfile` does (the sample configuration, `npm install`, `npm run build`).

**Source patches.** `patches/*.patch` are the kit's own fixes to the source, applied in name
order before building (and named in the changelog). A patch that no longer applies stops the
build, and one the source already contains is reported so it can be deleted. Currently none
(the last one, moving the mining pool list and logos from `Retropex/` to `Horizon-btc/`, is
in the source now).

**Version.** For a commit tagged `v<version>`: `<version>`. Otherwise a snapshot after it:
`<version>+git<commit date UTC>.<commit>`, e.g. `3.3.1+git20261002.195747.cf4ec16`, which
grows with every newer commit of a branch, so apt sees each build of a moved branch as an
upgrade. A pre-release suffix (`3.4.0-dev`) becomes `3.4.0~dev`.

**Debian revision** (unless `--revision` is given): `1` for a new upstream version; the same
revision again if nothing that goes into the packages changed; previous + 1 when the same
commit is rebuilt with different inputs (toolchains, `packaging/`, the build script and the
`lib/` files it uses, the package settings in `config.env`). Publishing settings, the publishing
and drift helpers and comment lines of the build script do not count. Builds are reproducible
in their timestamps (all are the changelog date).

**Workspace** (`WORKSPACE` in `config.env`):

```
cache/      downloads (by sha256), npm and cargo caches, assets/ (logos and promo video)
tools/      node-<v>, rust-<v>
src/        mempool-<commit> checkouts (builds run in them; reset afterwards)
build/      backend-<commit>-<arch>, frontend-<commit> (reused while the recipe is unchanged)
stage/      staging trees (deleted once the packages are built)
out/        mempool_<v>_<arch>.deb, mempool-frontend_<v>_all.deb (+ .sha256, .buildinfo,
            .lintian); built and checked in out/.incoming/, moved here only after every check
state/      changelog and last build (version, revision, input fingerprint)
xdg/, tmp/  private HOME, config, caches and temporary files of the build
logs/
```

Other options: `--clean` rebuilds this commit's backend and frontend instead of using the
cache. `--prune N` keeps the N newest commits (sources, builds and their packages in `out/`).
`--message` adds a changelog line and therefore needs a new revision. A version older than
the last one built in a workspace is refused.

## publish-mempool-deb.sh

`publish-mempool-deb.sh [--init] [--url URL] [--key-name NAME] [--repo DIR] [--dist NAME]
[--component NAME] [--arches LIST] [--key FPR] [--keyring FILE] [--replace] [--unchecked]
[--prune-pool N] [file.deb ...]`

Copies packages into `pool/`, regenerates `Packages` for each architecture, writes `Release`
and signs it (`InRelease`, `Release.gpg`). Nothing in the repository changes until the new
signature verifies against apt's keyring for the repository; indexes are published by hash
(`Acquire-By-Hash`) with the signed `Release` last, and every file is written under a
temporary name and renamed into place, so clients never see a half-written or mixed state.

It refuses: a pool file with the same name but different content (unless `--replace`; bump
the revision instead), a `.deb` that does not read back completely, whose architecture the
repository does not index, or without the `.sha256` file the build writes only after the
smoke test and Lintian passed (unless `--unchecked`), and a repository in which the newest
`mempool` would not find its `mempool-frontend` of the same commit (or the other way round).
Only one publish per repository runs at a time; it warns when the signing key expires within
180 days. With no `.deb` arguments it only re-signs.

## Setting up a repository

On the machine that will serve the repository, once:

```sh
./publish-mempool-deb.sh --init --url http://<repository-host>/mempool ~/mempool-deb-build/out/mempool*_*.deb
```

`--init` is idempotent. It creates `/srv/apt/mempool/{pool,dists}` (`--repo` to change),
uses the key in `REPO_KEY` or generates a **passphrase-less** signing key (5 years) and writes
its fingerprint to `config.env`, installs the public key as
`/etc/apt/keyrings/mempool-archive-keyring.gpg` on this machine, and puts the public key and a
ready `mempool.sources` into the repository root. Run again with a new `--url` when the server
moves: it rewrites `mempool.sources` and keeps the key. It does not configure a web server:
serve `/srv/apt` so that the URL points at the repository directory (nginx:
`location /mempool/ { alias /srv/apt/mempool/; }`).

On each client:

```sh
sudo install -d /etc/apt/keyrings
curl -fsSL http://<repository-host>/mempool/mempool-archive-keyring.gpg | sudo tee /etc/apt/keyrings/mempool-archive-keyring.gpg >/dev/null
curl -fsSL http://<repository-host>/mempool/mempool.sources | sudo tee /etc/apt/sources.list.d/mempool.sources >/dev/null
sudo apt update && sudo apt install mempool
```

Fetch the key over a network you trust (or copy it out of band): plain HTTP does not
authenticate the key itself.

**Back up `~/.gnupg` and `config.env`** of the publishing user: with the key lost, every client
has to be given a new one. Before the key expires, extend it
(`gpg --quick-set-expire "$REPO_KEY" 5y`), copy the public key to the keyring file and the
repository root again, re-run `./publish-mempool-deb.sh`, and fetch the key again on clients.

## Releasing a new version

```sh
./build-mempool-deb.sh                                    # the branch's new head
./publish-mempool-deb.sh ~/mempool-deb-build/out/mempool*_3.3.1+git20261105*.deb
```

Clients then run `sudo apt update && sudo apt upgrade`. If the build stops on an upstream recipe
change, see the drift guard under [Safeguards](#safeguards). Every published version stays in
`pool/` for rollbacks; `--prune-pool N` keeps the N
newest of each package (at least 2).

## Both architectures (amd64 and arm64)

The frontend package (`all`) comes from the amd64 build. On the arm64 machine (a Raspberry Pi
with Debian), build only the backend of the same commit, copy it to the repository host and
publish it next to the others:

```sh
./build-mempool-deb.sh <commit> --only backend            # on the arm64 machine
scp pi:mempool-deb-build/out/mempool_<version>_arm64.deb{,.sha256} .
./publish-mempool-deb.sh mempool_<version>_arm64.deb
```

Build the same commit on both (`build-mempool-deb.sh <commit>` with the hash the amd64 build
printed, not the branch name, in case the branch moved in between). The revisions do not have to
match: `mempool` accepts any `mempool-frontend` of the same upstream version.

## Packages built by CI (instead of building yourself)

CI builds and tests both architectures on every push but keeps no packages. To get packages to
publish, start the workflow by hand (**Actions → ci → Run workflow**) with:

- `keep_packages` ticked;
- `arch`: `arm64` for a Raspberry Pi, `amd64`, or `both` (all are built and tested either way);
- `revision`: the Debian revision, 1–999, **higher than the one your repository already has for
  this upstream version** (`apt-cache policy mempool` on a client shows it; 1 for a new upstream
  version). A CI build starts from an empty workspace and dates its changelog itself, so its
  `-1` is not the file your own build called `-1`, and the publish script refuses a different
  file under a published name. Empty: automatic, which suits only a version not published yet.

After every test passed, the run keeps `mempool-deb-<arch>-<version>` (the `.deb` files with
their `.sha256` and `.buildinfo`) for 2 days. It holds both packages: `mempool` for that
architecture and `mempool-frontend` (`all`). Download it from the run's page (signed in to
GitHub), then on the repository host:

```sh
mkdir ~/ci-debs && cd ~/ci-debs && unzip ~/mempool-deb-arm64-<version>.zip
~/mempool-deb/publish-mempool-deb.sh --prune-pool 2 ./*.deb   # checks each .sha256
sudo apt update && sudo apt upgrade
```

Once you publish CI's packages, keep using them, or give your own builds a `--revision` above
CI's: two builds must never give the same version different contents. On a public repository
any signed-in GitHub user can download the kept packages while they exist; mind the licensing
notes below.

## On the client

`apt install mempool`:

- creates the `mempool` system user, writes `/etc/mempool/mempool-config.json` from the
  release's own sample (MariaDB over its socket with a generated password, `MEMPOOL.BACKEND`
  `"none"`, cache in `/var/cache/mempool`, logs to the journal), creates the MariaDB database
  and user, and starts `mempool.service`;
- enables the nginx site on port 4080 (`mempool-nginx enable`, settings in
  `/etc/mempool/nginx.env`) and renders the web configuration
  (`/etc/mempool/frontend-config.json` → `/resources/config.js`, re-rendered automatically
  whenever that file changes).

For HTTPS with a certificate from a CA your devices already trust (mkcert's, for example):

```bash
sudo mempool-nginx setup-tls --name mempool.home \
    --ca "$(mkcert -CAROOT)/rootCA.pem" --ca-key "$(mkcert -CAROOT)/rootCA-key.pem"
```

It issues a certificate for that name (or an IPv4 address) into `/etc/mempool/tls` and serves
HTTPS on 443 (`LISTEN_HTTPS`). `LISTEN_HTTP` (4080) then only redirects to HTTPS: set it to
80 for `http://mempool.home/` to redirect too, or empty for no redirect, and run
`sudo mempool-nginx enable`. Renewal is manual (`sudo mempool-nginx renew`, 30 days before
expiry; `status` shows the date and the days left) unless `--timer` enables
`mempool-tls-renew.timer`. `man mempool-nginx` has the details.

Better: keep your root CA key off the server. Make an intermediate CA for it (signed by your
root, `pathlen:0`), and give that to `setup-tls --ca` / `--ca-key`, with the root certificate as
`--root` (required; each new certificate is checked up to it as devices check it, before
anything changes). The site then serves the certificate plus the intermediate (`--chain` adds
more), and your devices still trust only the root. mkcert's root can't do this: it is made with
`pathlen:0`, so devices reject anything below an intermediate of it (`setup-tls` refuses with
"path length constraint exceeded"). A stolen server then gives away only the intermediate,
which you can stop using.

Each issued pair goes into its own directory under `/etc/mempool/tls/versions/`, taken into use
by switching one `current` symlink: a crash never pairs a new key with an old certificate, a
pair nginx rejects is switched back, only the pair in use is kept, and the timer and a manual
run never interleave (lock). Pairs from older package versions stay as they are until the next
`renew` or `setup-tls` moves them into this layout.

A site you wrote yourself at `/etc/nginx/sites-available/mempool` (from a mempool installed
by hand, say) is never overwritten. To let `mempool-nginx` take over, move it and its
`sites-enabled` link away and run `setup-tls`; the frontend's README.Debian has the steps.

Then set `CORE_RPC` (your Bitcoin node; cookie authentication works) in
`/etc/mempool/mempool-config.json` and `sudo systemctl restart mempool`; optionally
`BACKEND` `"electrum"` with an Electrum server for address lookups. Upgrades never change
either configuration file. Details (rollback, sandbox, removal):
`/usr/share/doc/mempool/README.Debian`.

## Safeguards

| Stage | What it guards against |
|---|---|
| **Preflight** (every build; `--check` runs only this) | Resolves the ref to a commit and the toolchains to verified downloads, checks the files the build relies on. |
| **Upstream drift guard** (`lib/drift.sh`, `upstream-reviewed/`) | The kit re-implements mempool's Docker recipes, nginx setup and frontend-config rendering, so it compares them with a reviewed snapshot: both Dockerfiles, the frontend entrypoint, `nginx.conf`, `nginx-mempool.conf`, `npm_package*.sh`, the `package.json` scripts and `file:` dependencies, `generate-config.js` and `rust/gbt/package.json`. Version numbers are normalised out (IPv4 addresses are not). Any other change stops the build with a diff: update the kit, then re-run with `--accept-upstream`. |
| **Isolation** | The build re-executes itself under `env -i` in its own process group; `HOME`, XDG directories, npm and cargo caches and `TMPDIR` live in the workspace. The backend's lock files must not change during the build (`npm ci`, `cargo --locked`, and a check afterwards); additions npm makes to the frontend's are recorded. |
| **Smoke test** (`lib/smoke-test.sh`) | Backend: every ELF object resolves its libraries, the bundled node runs, the Rust module loads, and the backend starts without network, database or node and answers `/api/v1/backend-info` with the right commit. Frontend: the language builds, the configuration link, the mining pool logos, the nginx site as `mempool-nginx` renders it, plain HTTP and HTTPS (only local upstreams; `nginx -t` without network if nginx is installed on the build machine) and the configuration renderer. |
| **Lintian** | Any error or warning fails the build; overrides cover the bundled application under `/opt/mempool` and, named one by one, the package's helper scripts in `/usr/lib/<package>`. Each has a comment saying why. At `--pedantic --display-info --display-experimental` the packages are clean apart from these overrides. The packages carry `md5sums` for `dpkg --verify` and `debsums`. |
| **Upgrades (in the package)** | Before an upgrade to a newer database schema, the database is dumped to `/var/backups/mempool` (newest 3 kept); an older schema than the database's is refused (`MEMPOOL_ALLOW_DOWNGRADE=1` overrides). If MariaDB is down at that moment (its own upgrade in the same apt run), `mempool.service` does the check before it starts mempool, retrying until the database is back. `/usr/lib/mempool/restore-dump` rolls back (safety dump first; leaves mempool masked until the older package is installed). The service restarts on failure, at most 10 times in 10 minutes, and stops mempool with SIGINT so that it saves its mempool disk cache. |
| **Publishing** | See [publish-mempool-deb.sh](#publish-mempool-debsh). |

## Layout

```
build-mempool-deb.sh      main build
publish-mempool-deb.sh    repository publishing
config.env.example        settings template (copy to config.env, which git ignores)
lib/toolchain.py          Node.js and Rust downloads + SHA-256 from .nvmrc and rust-toolchain
lib/nginx-site.py         nginx site template from upstream's nginx.conf and nginx-mempool.conf
lib/drift.sh              upstream recipe snapshots and comparison
lib/smoke-test.sh         functional checks of the staged trees
packaging/mempool/        backend: DEBIAN scripts, systemd unit, helpers, shared DB functions
packaging/mempool-frontend/  frontend: DEBIAN scripts, config renderer and its path unit
patches/                  the kit's fixes to the source (git patches, applied in order)
packaging/doc/            copyright, README.Debian and Lintian override templates
upstream-reviewed/        reviewed upstream recipes (AGPL-3.0, see its NOTICE)
tests/                    test suites (see "Tests")
```

## Tests

| Suite | What it does | Where to run it |
|---|---|---|
| `tests/build-test.sh [workspace]` | Argument checks, `--check`, reproducibility (an unchanged rebuild gives byte-identical packages), revision reuse and bumps, `--only backend`, and the guards: upstream drift, `--accept-upstream`, obsolete or failing patches, a failing smoke test or Lintian warning leaving no publishable package and the state unchanged. Works on copies of the kit and of a workspace with a finished build (about 2 GB extra disk, network for `git ls-remote` and a backend rebuild). | the build machine |
| `tests/publish-test.sh` | `--init` (and its refusal of another key's keyring), signing, by-hash, what apt reads back, idempotent re-publishing, every refusal (no or wrong `.sha256`, truncated, wrong architecture, changed content under a published name, a mempool without its matching frontend, a concurrent publish, `--dist`, `--component` or `--arches` values that are paths) leaving the repository unchanged and nothing written outside it, `--replace`, `--unchecked`, leftovers of an interrupted publish, `--prune-pool` (also keeping files a second distribution still lists). Uses a temporary repository and keyring with small stand-in packages, and REPO_KEY. | the repository machine |
| `tests/package-test.sh <out-dir>` | Installs the packages from `<out-dir>` and goes through their life: installed state (permissions, sandbox, nginx also without network, web interface, API, database), a MariaDB restart, reinstallation, upgrades with and without a schema change (dump, a dump failing part-way refusing the upgrade, `MEMPOOL_SKIP_PREUPGRADE_DUMP`, `MEMPOOL_PREUPGRADE_KEEP`), `restore-dump` (also with its safety dump failing: nothing changed), the downgrade guard and `MEMPOOL_ALLOW_DOWNGRADE`, the deferred check with MariaDB down (and reinstalled in the same apt run), configuration files kept across upgrades, invalid frontend JSON, the site's port changed in `nginx.env` and the site written again on upgrade, an administrator-disabled site, removal, purge and reinstallation on the kept database, a first installation while nginx's configuration is broken. Upgrades use copies of the packages under a higher version, never published. | **a test machine only**: it purges the packages, restarts MariaDB and nginx and rewrites the schema version in the database |
| `tests/nginx-test.sh <out-dir> [older-frontend.deb]` | `mempool-nginx`: the plain HTTP site after installation, HTTPS with a certificate of your own (pages, API, WebSocket, HSTS, the redirect with its port), invalid settings, disable kept across upgrades, foreign site files never overwritten, a `sites-enabled` link to another site left alone (enable, disable, upgrade, purge), `setup-tls` from a throw-away CA (refusals, a host name and an IPv4 address), manual and `--force` renewal, the certificate layout (links, one pair kept, permissions), renewal failures that must keep the pair in use (wrong CA key, `nginx -t` failing, a concurrent run, an interrupted run, unknown arguments), the move from the older flat layout, intermediate CAs one and two levels deep (`--root`, `--chain`; a missing or wrong `--root`, a `pathlen:0` root as mkcert makes, a renewal without `ROOT`), `enable` without openssl, the sandboxed renewal service and timer, a missing CA key, purge. With an earlier `mempool-frontend` whose site was a configuration file: the upgrade from it unchanged, unchanged but disabled, and changed (kept, said once). Run after `package-test.sh`. | **a test machine only**: it purges `mempool-frontend` and changes nginx's configuration |
| `tests/upgrade-test.sh <earlier-dir> <new-dir>` | The upgrade from an earlier build of the kit with a user's state in place: data in the database, an HTTPS site from `setup-tls`, changed settings. Both packages upgrade without a prompt, keep the settings, the data, the certificate and the site, answer over HTTPS, renew; purge afterwards. | **a test machine only**: it purges and reinstalls the packages |
| `tests/reboot-test.sh prepare <out-dir>`, reboot, `tests/reboot-test.sh check` | A fresh installation, then after the reboot: MariaDB, nginx, mempool and the config watcher started by themselves, no failed units, the web interface and the backend answer. | **a test machine only** (CI restarts its test container) |

**CI** (`.github/workflows/ci.yml`, on every push to main, pull request, or by hand with a
source ref): `bash -n` and `shellcheck` on every script; then, on amd64 and arm64, a full build
in a Debian 13 container (drift guard, smoke test, Lintian), preceded by a build of the kit
commit before it in the same workspace, and on a Debian 13 container with systemd as PID 1
(`tests/debian13-systemd.Dockerfile`, also usable locally): `package-test.sh`, `nginx-test.sh`,
`publish-test.sh` (with a throw-away signing key), `upgrade-test.sh` from the earlier commit's
build (skipped, with a notice, when the packages did not change or that build fails) and
`reboot-test.sh` around a restart of the container. `build-test.sh` runs weekly and when
started by hand with `build_test` (amd64). CI never publishes, and the packages stay inside
each job unless a run started by hand asks to keep them (see
[Packages built by CI](#packages-built-by-ci-instead-of-building-yourself)). Only the download caches are kept between runs. A container restart boots systemd
again, but with the network already up: the boot-order check below still needs a real machine.

Reboot the test machine after `package-test.sh` and check that nginx and mempool come up:
nginx must start before the network is up (a site that names a remote host fails then).

## Licensing

**This kit** is licensed under the GNU General Public License, version 3 or later; see
[LICENSE](LICENSE). The reviewed copies of upstream recipes in
[`upstream-reviewed/`](upstream-reviewed/NOTICE) remain under mempool's AGPL-3.0.

The packages it builds contain mempool (AGPL-3.0: distributing them means offering the
corresponding source, which the packages record as repository and commit), Node.js (MIT and
others) and npm packages and Rust crates under their own licences, listed in
`/usr/share/doc/<package>/third-party-*-licenses.tsv`. mempool's licence grants no right to the
Mempool Space K.K. trademarks; keep the repository private, or read
<https://mempool.space/trademark-policy> before sharing packages.

This project is not affiliated with Mempool Space K.K.
