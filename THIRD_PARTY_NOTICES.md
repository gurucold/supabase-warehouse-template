# Third-Party Notices

This repository includes and adapts configuration and database initialization files
from the Supabase project:

- Project: Supabase
- Source: https://github.com/supabase/supabase
- License: Apache License 2.0

The affected material includes `docker/volumes/db/roles.sql` (earlier releases also carried `_supabase.sql` and `pooler.sql`, now removed;
the pooler's objects come from `scripts/configure-pooler.sql`) and the Supavisor configuration (`docker/volumes/pooler/pooler.exs`). (`docker/volumes/db/00-bootstrap.sql` is original to this repository.) Those files remain subject to their
upstream Apache-2.0 terms and notices. The repository's MIT license applies to
the original warehouse-template code and does not replace third-party licenses.

The complete Apache License 2.0 text is included at
`LICENSES/Apache-2.0.txt`.

The edge functions carry third-party libraries as built files. The first is
`functions/vendor/jose.mjs` (`jose` 6.2.18, MIT, Filip Skokan). supabase-js is
no longer bundled: the functions reach PostgREST and Storage through
`functions/_shared/supabase-rest.ts`, original project code on plain `fetch`.
The licence text of every package `jose.mjs`, `ipp.mjs` and `anthropic.mjs` may
contain is in `functions/vendor/LICENSES.txt`; the exact versions are in
`scripts/edge-vendor/package-lock.json`. `jose` at the same version is also
the locked local development dependency the unit tests use. The printing
functions also carry `ipp` 2.0.1 (MIT, William Kapke) as the built file
`functions/vendor/ipp.mjs`, so a worker downloads nothing when it prints.
`functions/vendor/anthropic.mjs` is the part of `@anthropic-ai/sdk` 1.22.0
(Apache-2.0, Anthropic; earlier contributions MIT) that sends one message to the
Claude API, with `@opentelemetry/api` 1.10.0 (Apache-2.0, OpenTelemetry Authors),
which it uses. Only the function that reads a photographed register page
(`read-grn-page`) loads it.

Eight container images are built from the recipes in `docker/` and published with each release: what they hold, under which
licences, and where its source is, is in "Published images" below. The other image of the Compose files, PostgREST, is pulled from
its publisher and not published here. The reviewed inventory, provenance boundary and maintainer attestation are in "Ownership
review" at the end of this file.

## Sensor bridge (GPL-3.0-or-later)

`docker/sensor-bridge/` is the optional Tapo sensor bridge (Compose profile
`sensors`, see `docs/SENSORS.md`). It uses python-kasa, which is licensed under
the GNU General Public License v3.0, so the bridge's own code in that directory
is licensed **GPL-3.0-or-later** (complete text in
`docker/sensor-bridge/LICENSE`), not MIT. The rest of this repository stays
MIT: the bridge is a separate program that talks to the backend only over HTTP
(the `ingest-sensor-readings` function through the gateway), and no other code
here imports the bridge or python-kasa.

`docker/sensor-bridge/requirements.txt` pins python-kasa and its dependencies, and pip installs them from PyPI when the image is
built. The built image is published with each release (`sensor-bridge`, see "Published images"), and whoever hands it on
distributes python-kasa and the bridge under the GPL (GPL-3.0 section 6). Their complete corresponding source goes with it:

- **The bridge:** this repository at the commit in the image's label `org.opencontainers.image.revision`, folder
  `docker/sensor-bridge`; the image also holds it in `/app`.
- **python-kasa:** the source archive its makers published for the installed version, unchanged, kept in
  `docker/sensor-bridge/licences/source/` with its checksum. The copy here stays when upstream removes its file, is in the "Source code"
  archives of each release, and is in the image at `/usr/share/licenses/warehouse/source/`. The build of the image fails when the
  archive is not the one of the installed version.

Running the bridge on one's own premises is not distribution.

| Project | Version | Licence | Upstream |
| --- | --- | --- | --- |
| python-kasa | 0.12.0 (`python-kasa==0.12.0` in `docker/sensor-bridge/requirements.txt`) | GPL-3.0 | https://github.com/python-kasa/python-kasa |

The other packages pinned in that file keep their own upstream licences; "Published images" lists each.

## Referenced publisher images

The Compose files and recipes start from these publisher images. PostgREST is pulled from its publisher and not republished; the
others are inside the images of the next section. Versions are the ones pinned in
`docker/docker-compose*.yml` and `docker/*/Dockerfile` at the time of writing.

| Project | Version | Licence | Upstream |
| --- | --- | --- | --- |
| nginx (official Docker image, Alpine Linux base) | 1.30.7 (`nginx:1.30.7-alpine-slim`, pinned by tag and index digest in `docker/nginx/Dockerfile`; the image's configuration is replaced by `docker/nginx/`) | BSD-2-Clause (nginx); the Alpine packages under their individual free-software licences | https://nginx.org, https://github.com/nginx/docker-nginx |
| PostgREST | v16.6 (`postgrest/postgrest:v16.6`, pinned by index digest) | MIT | https://github.com/PostgREST/postgrest |
| PostgreSQL (official Docker image) | 18.7 (`postgres:18.7-trixie`, pinned by tag and index digest in `docker/postgres/Dockerfile`; the Supabase PostgreSQL image is no longer used) | PostgreSQL License for PostgreSQL; Debian packages under their individual free-software licences | https://hub.docker.com/_/postgres and https://www.postgresql.org/ |
| Supavisor | 2.10.1 (base of `docker/supavisor/Dockerfile`) | Apache-2.0 | https://github.com/supabase/supavisor |
| Supabase edge-runtime | v1.79.3 (only its `edge-runtime` binary is copied, onto `debian:bookworm-slim`, by `docker/edge-runtime/Dockerfile`) | MIT | https://github.com/supabase/edge-runtime |
| Chrome for Testing (chrome-headless-shell) | 159.0.8154.112 (`ARG CHS_VERSION` in `docker/pdf-renderer/Dockerfile`, downloaded at build time and checked against `ARG CHS_SHA256`) | BSD-3-Clause (Chromium), plus the bundled third-party notices of the archive | https://googlechromelabs.github.io/chrome-for-testing/ and https://www.chromium.org/ |
| puppeteer-core | 26.1.0 (`docker/pdf-renderer/package.json`, pinned exactly) | Apache-2.0 | https://github.com/puppeteer/puppeteer |
| CUPS container base image: Ubuntu | 22.04 (`ubuntu:22.04`, `docker/cups/Dockerfile`) | Ubuntu packages under their individual free-software licences; CUPS itself Apache-2.0 with upstream's stated exceptions | https://hub.docker.com/_/ubuntu and https://github.com/OpenPrinting/cups |
| Sensor bridge base image: Python | 3.15-slim-bookworm (`python:3.15-slim-bookworm`, `docker/sensor-bridge/Dockerfile`) | Python under PSF-2.0; Debian packages under their individual free-software licences | https://hub.docker.com/_/python and https://github.com/python/cpython |

## Published images

**Which, where and since when.** Every release since `v0.7.0-rc.1` (2026-10-31) that has a `release-images.json` publishes the images
built from `docker/`: `gateway`, `storage`, `functions`, `db`, `pdf-renderer` and the optional `supavisor`, `cups` and `sensor-bridge`. They
are public, at `ghcr.io/gurucold/supabase-warehouse-template/<service>:<tag>`; those of `v0.7.0-rc.1`, `v0.7.0` and `v0.8.0-rc.2` are under the
name the repository had then, which their `release-images.json` gives. Handing on such an image is redistribution of everything in it.

**What the licences ask for, and where it is.** From the first release after this review each image answers for itself: the folder
`/usr/share/licenses/warehouse` in it holds `NOTICE.txt`, which says what is in the image and where the source of each part is, and the
texts that the packages do not bring themselves. The labels `org.opencontainers.image.source`, `.documentation` and `.licenses` name this
repository, this file and the licences.

| The licence asks for | Among them | Where it is |
| --- | --- | --- |
| The licence text and the copyright notice | MIT, BSD, ISC, Apache-2.0 | In the image: Debian and Ubuntu packages in `/usr/share/doc/<package>/copyright`, npm and Python packages in their own folder, Node.js in `/usr/local/LICENSE`, Chrome in `/opt/chs/LICENSE.headless_shell`; everything else in `/usr/share/licenses/warehouse` |
| The source, for the sensor bridge and python-kasa | GPL-3.0-or-later | In the image and in this repository at the release's tag ("Sensor bridge" above) |
| The source, for what this project takes unchanged from a distribution or publisher | GPL, LGPL, AGPL, MPL | `NOTICE.txt` in the image names the publisher's archive that keeps the source of the exact version: snapshot.debian.org, launchpad.net, Alpine's aports and distfiles, apt-archive.postgresql.org, chromium.googlesource.com, crates.io, hex.pm. This project keeps no copy of these |

**The review.** The tables were read from the images by `node scripts/image-licences.mjs`; the names are those the packages give
themselves, so a package with files under several licences, or with a choice of licences, is counted under each. "The text and the
notices" includes the acknowledgement that BSD-4-Clause and OpenSSL ask for. Documentation licences (GFDL) are of the packages' texts. The
same command, run by the image scan, stops a release when an image holds a licence that is not here
([CONTAINER_SECURITY.md](docs/CONTAINER_SECURITY.md#licences-of-the-published-images)).

<!-- image-licences: written by scripts/image-licences.mjs renew -->
Read from the images on 2026-12-22. The packages under each licence are in [`docker/image-licences.json`](docker/image-licences.json).

### `gateway`

Recipe `docker/nginx`, on Alpine Linux v3.24, 21 packages.

| In the image | Its licences ask for | Licences (number of packages) |
| --- | --- | --- |
| Packages of the operating system | the source, and the text | GPL-2.0-only (8), GPL-2.0-or-later (1), GPL-3.0-or-later (1), LGPL-2.1-or-later (2), MPL-2.0 (1) |
| Packages of the operating system | the text and the notices | Apache-2.0 (2) |
| Packages of the operating system | the text | BSD-2-Clause (2), BSD-3-Clause (1), MIT (6), Zlib (1) |
| Packages of the operating system | nothing | 1 under names that are no SPDX licence |
| Scripts of the official nginx image and of this project | the text | BSD-2-Clause AND MIT |

- Scripts of the official nginx image and of this project: text `/usr/share/licenses/warehouse/OTHER.txt`; source https://github.com/nginx/docker-nginx, https://github.com/gurucold/supabase-warehouse-template.

### `storage`

Recipe `docker/storage`, on Alpine Linux v3.24, 881 packages.

| In the image | Its licences ask for | Licences (number of packages) |
| --- | --- | --- |
| npm packages | the text and the notices | Apache-2.0 (164) |
| npm packages | the text | BSD-3-Clause (16), BlueOak-1.0.0 (6), ISC (20), MIT (285), Python-2.0 (1) |
| npm packages | nothing | 0BSD (1), CC0-1.0 (1), Unlicense (1) |
| Packages of the operating system | the source, and the text | GPL-2.0-only (8), GPL-2.0-or-later (4), LGPL-2.1-or-later (3), MPL-2.0 (1) |
| Packages of the operating system | the text and the notices | Apache-2.0 (2) |
| Packages of the operating system | the text | BSD-2-Clause (1), MIT (5), Zlib (1) |
| Supabase Storage | the text and the notices | Apache-2.0 |
| Node.js and the libraries in it | the text and the notices | MIT AND BSD-3-Clause AND ISC AND Zlib AND Apache-2.0 AND Unicode-3.0 |
| The entrypoint of the official Node.js image | the text | MIT |

- Supabase Storage: text `/usr/share/licenses/warehouse/OTHER.txt`; source https://github.com/supabase/storage.
- Node.js and the libraries in it: text `/usr/local/LICENSE`; source https://github.com/nodejs/node.
- The entrypoint of the official Node.js image: text `/usr/share/licenses/warehouse/OTHER.txt`; source https://github.com/nodejs/docker-node.

### `functions`

Recipe `docker/edge-runtime`, on Debian GNU/Linux 12 (bookworm), 920 packages.

| In the image | Its licences ask for | Licences (number of packages) |
| --- | --- | --- |
| Rust packages in the program | the source, and the text | MPL-2.0 (3) |
| Rust packages in the program | the text and the notices | Apache-2.0 (500), Apache-2.0 WITH LLVM-exception (3), OpenSSL (1), 2 under other names that are no SPDX licence |
| Rust packages in the program | the text | BSD-1-Clause (1), BSD-2-Clause (3), BSD-3-Clause (14), BSL-1.0 (5), CDLA-Permissive-2.0 (2), ISC (12), MIT (610), Unicode-3.0 (19), Unicode-DFS-2016 (2), Zlib (8) |
| Rust packages in the program | nothing | 0BSD (1), CC0-1.0 (2), Unlicense (9) |
| The program and other libraries in it | the text and the notices | Apache-2.0 (2), Apache-2.0 WITH LLVM-exception (3) |
| The program and other libraries in it | the text | BSD-3-Clause (1), BSL-1.0 (1), MIT (4), Unicode-3.0 (1) |
| npm packages | the text | MIT (2) |
| Packages of the operating system | the source, and the text | BSD-3-clause and/or GPL-3+ (1), GFDL-1.2-only (3), GFDL-1.2-or-later (1), GFDL-1.3+-no-invariant (1), GFDL-1.3-only (2), GFDL-NIV-1.3-only (3), GFDL-NIV-1.3-or-later (2), GPL (11), GPL (version not named) (8), GPL with automake exception (1), GPL-1.0-only (2), GPL-1.0-or-later (3), GPL-2.0-only (34), GPL-2.0-only WITH exception (2), GPL-2.0-or-later (52), GPL-2.0-or-later WITH exception (7), GPL-3.0-only (7), GPL-3.0-or-later (29), GPL-3.0-or-later WITH exception (12), ISC and/or LGPL-2.1+ (1), LGPL (8), LGPL (version not named) (8), LGPL-2.0-only (5), LGPL-2.0-or-later (18), LGPL-2.1-only (4), LGPL-2.1-or-later (23), LGPL-3.0-only (1), LGPL-3.0-or-later (18), MPL-1.1 (1), MPL-2.0 (1), Ms-PL (1), SMAIL-GPL (1), Sleepycat (1) |
| Packages of the operating system | the text and the notices | Apache-2.0 (9), BSD-4-Clause (8), 2 under other names that are no SPDX licence |
| Packages of the operating system | the text | Artistic-1.0-Perl (7), Artistic-2.0 (1), BSD-2-Clause (7), BSD-3-Clause (36), BSL-1.0 (1), Beerware (5), CC-BY-3.0 (1), FSFAP (2), FSFULLR (3), HPND (2), ISC (15), Latex2e (6), MIT (27), X11 (10), Zlib (8), 44 under other names that are no SPDX licence |
| Packages of the operating system | nothing | CC0-1.0 (4), 5 under other names that are no SPDX licence |
| Supabase Edge Runtime with Deno, V8 and the Rust packages listed above | the text | MIT |

- Supabase Edge Runtime with Deno, V8 and the Rust packages listed above: text `/usr/share/licenses/warehouse/PACKAGES.txt`; source https://github.com/supabase/edge-runtime.

### `db`

Recipe `docker/postgres`, on Debian GNU/Linux 13 (trixie), 148 packages.

| In the image | Its licences ask for | Licences (number of packages) |
| --- | --- | --- |
| Packages of the operating system | the source, and the text | GFDL-1.2-only (3), GFDL-1.2-or-later (1), GFDL-1.3+-no-invariant (1), GFDL-1.3-only (2), GFDL-1.3-or-later (1), GFDL-NIV-1.3-only (3), GFDL-NIV-1.3-or-later (6), GPL (8), GPL (version not named) (6), GPL with automake exception (1), GPL-1.0-only (2), GPL-1.0-or-later (10), GPL-2.0-only (44), GPL-2.0-only WITH exception (5), GPL-2.0-or-later (80), GPL-2.0-or-later WITH exception (10), GPL-2.with.nonstandard.Autoconf-data.exception (1), GPL-3.0-only (12), GPL-3.0-or-later (48), GPL-3.0-or-later WITH exception (20), LGPL (10), LGPL (version not named) (7), LGPL-2.0-only (1), LGPL-2.0-or-later (28), LGPL-2.1-only (8), LGPL-2.1-or-later (45), LGPL-2.1-or-later WITH exception (4), LGPL-3.0-only (2), LGPL-3.0-or-later (31), MPL-1.1 (1), Ms-PL (1), SMAIL-GPL (1), Sleepycat (1) |
| Packages of the operating system | the text and the notices | Apache-2.0 (7), BSD-4-Clause (9), 5 under other names that are no SPDX licence |
| Packages of the operating system | the text | Artistic-1.0-Perl (14), Artistic-2.0 (4), BSD-2-Clause (26), BSD-3-Clause (57), BSL-1.0 (6), Beerware (7), CC-BY-3.0 (1), FSFAP (11), FSFUL (2), FSFULLR (9), HPND (4), ISC (29), Latex2e (2), MIT (55), MIT-CMU (2), PostgreSQL (4), Unicode-DFS-2016 (5), X11 (16), Zlib (12), curl (2), 97 under other names that are no SPDX licence |
| Packages of the operating system | nothing | 0BSD (3), CC0-1.0 (15), 5 under other names that are no SPDX licence |
| Scripts of the official PostgreSQL image and of this project | the text | MIT |

- Scripts of the official PostgreSQL image and of this project: text `/usr/share/licenses/warehouse/OTHER.txt`; source https://github.com/docker-library/postgres, https://github.com/gurucold/supabase-warehouse-template.

### `supavisor`

Recipe `docker/supavisor`, on Debian GNU/Linux 13 (trixie), 428 packages.

| In the image | Its licences ask for | Licences (number of packages) |
| --- | --- | --- |
| Rust packages in the program | the text and the notices | Apache-2.0 (64), Apache-2.0 WITH LLVM-exception (2) |
| Rust packages in the program | the text | BSD-3-Clause (1), BSL-1.0 (1), ISC (1), MIT (65), Unicode-DFS-2016 (1) |
| Rust packages in the program | nothing | Unlicense (2) |
| Erlang and Elixir packages in the program | the source, and the text | MPL-2.0 (1) |
| Erlang and Elixir packages in the program | the text and the notices | Apache-2.0 (39) |
| Erlang and Elixir packages in the program | the text | BSD-2-Clause (1), BSD-3-Clause (2), ISC (4), MIT (41), PostgreSQL (1) |
| The program and other libraries in it | the text and the notices | Apache-2.0 (3) |
| Packages of the operating system | the source, and the text | CC-BY-SA-4.0 (1), GFDL (version not named) (8), GFDL-1.2-only (24), GFDL-1.2-or-later (1), GFDL-1.3+-no-invariant (1), GFDL-1.3-only (3), GFDL-1.3-or-later (1), GFDL-NIV-1.3-only (3), GFDL-NIV-1.3-or-later (7), GPL (13), GPL (version not named) (34), GPL with automake exception (1), GPL-1.0-only (2), GPL-1.0-or-later (24), GPL-2+-Autoconf (1), GPL-2+-Autoconf-Archive (1), GPL-2+-autoconf-exception (2), GPL-2+-libtool-exception (1), GPL-2+-or-X11 (1), GPL-2.0-only (68), GPL-2.0-only WITH exception (6), GPL-2.0-or-later (128), GPL-2.0-or-later WITH exception (24), GPL-3+-autoconf-exception (2), GPL-3.0-only (16), GPL-3.0-or-later (77), GPL-3.0-or-later WITH exception (29), LGPL (10), LGPL (version not named) (35), LGPL-2.0-only (6), LGPL-2.0-or-later (33), LGPL-2.1-only (12), LGPL-2.1-or-later (61), LGPL-2.1-or-later WITH exception (8), LGPL-3.0-only (2), LGPL-3.0-or-later (29), MPL-1.1 (1), MPL-2.0 (2), Ms-PL (1), SMAIL-GPL (1), Sleepycat (1) |
| Packages of the operating system | the text and the notices | Apache-2.0 (17), BSD-4-Clause (15), 9 under other names that are no SPDX licence |
| Packages of the operating system | the text | AFL-2.1 (6), Artistic-1.0-Perl (46), Artistic-2.0 (4), BSD-2-Clause (50), BSD-3-Clause (85), BSL-1.0 (8), Beerware (8), Boehm-GC (1), CC-BY-3.0 (1), CC-BY-4.0 (1), FSFAP (18), FSFUL (4), FSFULLR (13), HPND (8), ISC (70), Latex2e (7), MIT (112), MIT-CMU (3), OLDAP-2.8 (2), PostgreSQL (3), Unicode-DFS-2016 (8), Vim (4), X11 (20), Zlib (34), curl (5), 138 under other names that are no SPDX licence |
| Packages of the operating system | nothing | 0BSD (9), CC0-1.0 (14), Unlicense (4), 5 under other names that are no SPDX licence |
| Supavisor with Erlang/OTP, Elixir and the packages listed above | the text and the notices | Apache-2.0 |

- Supavisor with Erlang/OTP, Elixir and the packages listed above: text `/usr/share/licenses/warehouse/PACKAGES.txt`; source https://github.com/supabase/supavisor.

### `cups`

Recipe `docker/cups`, on Ubuntu 22.04.5 LTS, 231 packages.

| In the image | Its licences ask for | Licences (number of packages) |
| --- | --- | --- |
| Packages of the operating system | the source, and the text | AGPL-3.0-only (4), AGPL-3.0-only WITH exception (1), AGPL-3.0-or-later (5), AGPL-3.0-or-later WITH exception (3), Apache-2.0-with-GPL2-LGPL2-Exception (11), GFDL (version not named) (3), GFDL-1.2-only (3), GFDL-1.2-or-later (1), GFDL-1.3+-no-invariant (1), GFDL-1.3-only (5), GFDL-NIV-1.3-or-later (3), GPL (6), GPL (version not named) (20), GPL-1.0-or-later (6), GPL-2+-autoconf-exception (1), GPL-2+-libtool-exception (1), GPL-2.0+OKI (2), GPL-2.0-only (57), GPL-2.0-only WITH exception (5), GPL-2.0-or-later (93), GPL-2.0-or-later WITH exception (4), GPL-3 GPL-3 for the fast_float plugin only (1), GPL-3+-autoconf-exception (1), GPL-3.0-only (12), GPL-3.0-or-later (47), GPL-3.0-or-later WITH exception (10), LGPL (7), LGPL (version not named) (10), LGPL-2.0-only (8), LGPL-2.0-or-later (25), LGPL-2.1+~OpenSSL (1), LGPL-2.1-only (17), LGPL-2.1-or-later (49), LGPL-2.1-or-later WITH exception (1), LGPL-3.0-only (1), LGPL-3.0-or-later (16), MPL-2.0 (2) |
| Packages of the operating system | the text and the notices | Apache-2.0 (26), BSD-4-Clause (17), OpenSSL (2), 6 under other names that are no SPDX licence |
| Packages of the operating system | the text | AFL-2.1 (3), Artistic-1.0-Perl (10), Artistic-2.0 (4), BSD-2-Clause (33), BSD-3-Clause (46), BSL-1.0 (1), Beerware (2), FSFAP (4), FSFUL (17), FSFULLR (3), FTL (4), HPND (27), ISC (22), MIT (89), MIT-CMU (2), X11 (9), Zlib (30), curl (2), 91 under other names that are no SPDX licence |
| Packages of the operating system | nothing | CC0-1.0 (12), 5 under other names that are no SPDX licence |
| The entrypoint of this project | the text | MIT |
| unminimize, a script of Ubuntu's base image (source package livecd-rootfs), and an empty folder of its Python | the source, and the text | GPL-2.0-or-later |

- The entrypoint of this project: text `/usr/share/licenses/warehouse/OTHER.txt`; source https://github.com/gurucold/supabase-warehouse-template.
- unminimize, a script of Ubuntu's base image (source package livecd-rootfs), and an empty folder of its Python: text `/usr/share/licenses/warehouse/OTHER.txt`, `/usr/share/common-licenses/GPL-2`; source in the image, it is a shell script, https://launchpad.net/ubuntu/+source/livecd-rootfs.

### `sensor-bridge`

Recipe `docker/sensor-bridge`, on Debian GNU/Linux 12 (bookworm), 113 packages.

| In the image | Its licences ask for | Licences (number of packages) |
| --- | --- | --- |
| Python packages | the source, and the text | GPL-3.0-or-later (1) |
| Python packages | the text and the notices | Apache-2.0 (8) |
| Python packages | the text | BSD-3-Clause (4), MIT (2), PSF-2.0 (2) |
| Python packages | nothing | MIT-0 (1) |
| Packages of the operating system | the source, and the text | BSD-3-clause and/or GPL-3+ (1), GFDL-1.2-only (3), GFDL-1.2-or-later (1), GFDL-1.3+-no-invariant (1), GFDL-1.3-only (2), GFDL-NIV-1.3-only (3), GFDL-NIV-1.3-or-later (5), GPL (11), GPL (version not named) (8), GPL with automake exception (1), GPL-1.0-only (2), GPL-1.0-or-later (3), GPL-2.0-only (35), GPL-2.0-only WITH exception (2), GPL-2.0-or-later (56), GPL-2.0-or-later WITH exception (7), GPL-3.0-only (9), GPL-3.0-or-later (32), GPL-3.0-or-later WITH exception (12), ISC and/or LGPL-2.1+ (1), LGPL (8), LGPL (version not named) (8), LGPL-2.0-only (5), LGPL-2.0-or-later (18), LGPL-2.1-only (4), LGPL-2.1-or-later (23), LGPL-3.0-only (1), LGPL-3.0-or-later (18), MPL-1.1 (1), MPL-2.0 (1), Ms-PL (1), SMAIL-GPL (1), Sleepycat (1) |
| Packages of the operating system | the text and the notices | Apache-2.0 (9), BSD-4-Clause (8), 2 under other names that are no SPDX licence |
| Packages of the operating system | the text | Artistic-1.0-Perl (7), Artistic-2.0 (1), BSD-2-Clause (7), BSD-3-Clause (37), BSL-1.0 (1), Beerware (5), CC-BY-3.0 (1), FSFAP (2), FSFULLR (3), HPND (2), ISC (15), Latex2e (6), MIT (28), X11 (11), Zlib (8), 45 under other names that are no SPDX licence |
| Packages of the operating system | nothing | CC0-1.0 (4), 5 under other names that are no SPDX licence |
| The sensor bridge | the source, and the text | GPL-3.0-or-later |
| The command of python-kasa, which is listed above | the source, and the text | GPL-3.0-or-later |
| Commands of the Python packages listed above | the text | MIT-0 AND BSD-3-Clause |
| Python, its libraries, and pip as the wheel its ensurepip carries | the text | PSF-2.0 AND MIT |

- The sensor bridge: text `/app/LICENSE`; source in the image, `/app` is the source, https://github.com/gurucold/supabase-warehouse-template.
- The command of python-kasa, which is listed above: text `/app/LICENSE`; source `/usr/share/licenses/warehouse/source/python_kasa-0.12.0.tar.gz`, https://github.com/gurucold/supabase-warehouse-template/tree/main/docker/sensor-bridge/licences/source.
- Commands of the Python packages listed above: text in the folder of each package; source https://pypi.org.
- Python, its libraries, and pip as the wheel its ensurepip carries: text `/usr/local/lib/python3.15/LICENSE.txt`; source https://github.com/python/cpython, https://github.com/pypa/pip.

### `pdf-renderer`

Recipe `docker/pdf-renderer`, on Debian GNU/Linux 13 (trixie), 166 packages.

| In the image | Its licences ask for | Licences (number of packages) |
| --- | --- | --- |
| npm packages | the text and the notices | Apache-2.0 (4) |
| npm packages | the text | BSD-3-Clause (1), ISC (4), MIT (14) |
| Packages of the operating system | the source, and the text | CC-BY-SA-3.0 (1), GFDL-1.2-only (4), GFDL-1.3+-no-invariant (1), GFDL-NIV-1.3-only (4), GFDL-NIV-1.3-or-later (2), GPL (9), GPL (version not named) (6), GPL with automake exception (1), GPL-1.0-only (2), GPL-1.0-or-later (5), GPL-2.0-only (40), GPL-2.0-only WITH exception (2), GPL-2.0-or-later (63), GPL-2.0-or-later WITH exception (3), GPL-3.0-only (7), GPL-3.0-or-later (29), GPL-3.0-or-later WITH exception (14), LGPL (10), LGPL (version not named) (4), LGPL-2.0-or-later (27), LGPL-2.1-only (4), LGPL-2.1-or-later (34), LGPL-2.1-or-later WITH exception (2), LGPL-3.0-only (1), LGPL-3.0-or-later (19), MPL-1.1 (1), MPL-2.0 (2), Ms-PL (1), SMAIL-GPL (1), Sleepycat (1) |
| Packages of the operating system | the text and the notices | Apache-2.0 (5), BSD-4-Clause (9), 5 under other names that are no SPDX licence |
| Packages of the operating system | the text | AFL-2.0 (1), AFL-2.1 (5), Artistic-1.0-Perl (8), Artistic-2.0 (1), BSD-2-Clause (21), BSD-3-Clause (36), BSL-1.0 (4), Beerware (6), CC-BY-3.0 (1), FSFAP (6), FSFUL (1), FSFULLR (5), FTL (1), HPND (18), ISC (22), Latex2e (1), MIT (58), OFL-1.1 (2), Unicode-DFS-2016 (3), X11 (11), Zlib (11), curl (2), 75 under other names that are no SPDX licence |
| Packages of the operating system | nothing | 0BSD (1), CC0-1.0 (4), 5 under other names that are no SPDX licence |
| The PDF renderer of this project | the text | MIT |
| chrome-headless-shell (Chrome for Testing) and the libraries in it | the source, and the text | BSD-3-Clause AND LGPL-2.1-or-later AND LGPL-2.0-or-later AND MPL-2.0 AND Apache-2.0 AND MIT AND Zlib AND ISC |
| Node.js and the libraries in it | the text and the notices | MIT AND BSD-3-Clause AND ISC AND Zlib AND Apache-2.0 AND Unicode-3.0 |
| The entrypoint of the official Node.js image | the text | MIT |

- The PDF renderer of this project: text `/usr/share/licenses/warehouse/OTHER.txt`; source https://github.com/gurucold/supabase-warehouse-template.
- chrome-headless-shell (Chrome for Testing) and the libraries in it: text `/opt/chs/LICENSE.headless_shell`; source https://chromium.googlesource.com/chromium/src.
- Node.js and the libraries in it: text `/usr/local/LICENSE`; source https://github.com/nodejs/node.
- The entrypoint of the official Node.js image: text `/usr/share/licenses/warehouse/OTHER.txt`; source https://github.com/nodejs/docker-node.
<!-- image-licences: end -->

## Maintained container source recipes

The dependency manifest under `docker/storage` is copied from the upstream version listed in
[CONTAINER_SECURITY.md](docs/CONTAINER_SECURITY.md) and modified to resolve
security updates. `docker/postgres` is the official PostgreSQL 18 image plus one small shell script of this repository
(`docker/postgres/gosu`, MIT, a `setpriv` shim that replaces the base image's `gosu` binary, which the recipe deletes: no
`gosu` source or binary is shipped, so there is no `gosu` licence to carry).
(The Alertmanager, node exporter, Postgres exporter, cAdvisor and Prometheus recipes were removed on 2026-10-19.) Recipe URLs and SHA-256 checksums identify the source archives.
The one third-party source archive committed here is python-kasa's (`docker/sensor-bridge/licences/source/`); no third-party executable is.

The PostgREST image is the publisher's static v16.6 image. The release-binary
identity check and the unresolved component inventory recorded in
[CONTAINER_SECURITY.md](docs/CONTAINER_SECURITY.md) were made for the earlier
v14.17 image and have not been repeated for v16.6.

Upstream license files were read from the Storage source archive (its license
from the matching release tag). The complete text and available NOTICE file
are retained under `LICENSES/storage/` (and `LICENSES/chrome-headless-shell/`, `LICENSES/puppeteer-core/` for the PDF renderer's downloaded and installed components). Storage uses Apache-2.0.
Dependencies keep their own upstream terms. The published images carry these licences too, see "Published images".

Pinned versions are required here and only here: `tests/gateway-config.test.mjs` fails when a version in Compose or a
Dockerfile is missing from the table above.

## Ownership review

Reviewed 2026-10-08 for the `v0.3.0` public template (fresh repository history), refreshed 2026-10-20 and 2026-10-21 for
the removal of the Supabase-derived components and the move to the official PostgreSQL image. Review dates before that are
in git history.

**Maintainer attestation.** The repository maintainer, `abhiguru`, confirms that they hold the rights needed to
redistribute the original backend source, SQL migrations, scripts, tests and documentation in this repository under its MIT
license, and the original sensor bridge code under `docker/sensor-bridge/` under GPL-3.0-or-later. This does not claim
ownership of Supabase-derived configuration, external modules, container images, trademarks or any other third-party
material. It is the maintainer's scoped factual confirmation for release review, not a blanket legal certification, and it
does not replace third-party license terms.

**What is no longer shipped.** The database runs the official `postgres:18` image (PostgreSQL licence). The Supabase
PostgreSQL image, its extensions (`pg_cron`, `pg_net`, `pgjwt`, `pg_graphql`, `supabase_vault`, `http`) and the
Supabase-derived Realtime, GoTrue, Studio, postgres-meta, Prometheus stack and wal-g sources and their `LICENSES/`
directories are gone. The baseline migration is a dump of the repository's own schema; the Supabase-shaped roles and
functions it carries are listed in `tests/baseline_roles.sql`. The earlier files are in the git tag `migrations-pre-baseline`.

**Inventory.**

| Material | Provenance | License / permission | Notice location |
| --- | --- | --- | --- |
| Warehouse functions, migrations, scripts, tests and documentation (everything outside `docker/sensor-bridge/`) | Original project work confirmed by the maintainer | MIT | `LICENSE` |
| Sensor bridge (`docker/sensor-bridge/`) | Original project work; installs python-kasa and its pinned dependencies from PyPI at image build time; the source archive of python-kasa is kept in `licences/source/`, unchanged | GPL-3.0-or-later (bridge code); GPL-3.0 (python-kasa) | `docker/sensor-bridge/LICENSE`; "Sensor bridge" section above |
| Supabase database initialization scripts (`docker/volumes/db/roles.sql`; `_supabase.sql` and `pooler.sql` no longer exist) and Supavisor configuration | Adapted from `supabase/supabase` self-hosting material; `docker/volumes/db/00-bootstrap.sql` is original | Apache-2.0 | `LICENSES/Apache-2.0.txt`; upstream copyright notices retained in copied files where present |
| `jose` | Vendored as one built file, `functions/vendor/jose.mjs` (esbuild from the locked npm package, checksummed in `functions/vendor/SHA256SUMS`); also the unit tests' locked development dependency | MIT, Filip Skokan | `functions/vendor/LICENSES.txt`; `scripts/edge-vendor/package-lock.json` |
| `ipp` | Vendored as one built file, `functions/vendor/ipp.mjs` (esbuild from the locked npm package, checksummed in `functions/vendor/SHA256SUMS`); used by the CUPS print path | MIT, William Kapke | `functions/vendor/LICENSES.txt`; `scripts/edge-vendor/package-lock.json` |
| `@anthropic-ai/sdk`, `@opentelemetry/api` | Vendored as one built file, `functions/vendor/anthropic.mjs` (esbuild from the locked npm packages, the Messages part of the SDK only, checksummed in `functions/vendor/SHA256SUMS`); used by `read-grn-page` | Apache-2.0 (Anthropic; its contributions before 1.0.0 MIT; OpenTelemetry Authors) | `functions/vendor/LICENSES.txt`; `scripts/edge-vendor/package-lock.json` |
| Source-built recipe (`docker/storage`) | Copied upstream manifest plus security patches; archives fetched by checksum at build time | Apache-2.0 | `LICENSES/storage/` and the section above |
| PDF renderer (`docker/pdf-renderer/`) | Original project work; downloads Chrome for Testing (chrome-headless-shell) at image build time (checksum pinned) and installs puppeteer-core with `npm ci`; fonts are Debian packages; of third-party material only licence texts are committed | MIT (renderer code); BSD-3-Clause plus bundled notices (Chrome for Testing); Apache-2.0 (puppeteer-core) | `LICENSES/chrome-headless-shell/`, `LICENSES/puppeteer-core/`; the archive's `LICENSE.headless_shell` stays in the image at `/opt/chs` |
| Referenced publisher images | Pulled when an image is built or an installation set up; not in the source archive | Per the table in "Referenced publisher images" | Exact tags and digests in `docker/docker-compose.yml` and `docker/*/Dockerfile` |
| Published images (`ghcr.io`) | Built from `docker/` by the release workflow | Per the tables in "Published images" | `/usr/share/licenses/warehouse` in each image; `docker/image-licences.json` |
| Licence texts for the published images (`docker/*/licences/`) | Copied from the packages they belong to; by `scripts/gather-licence-texts.mjs` for the edge runtime and Supavisor | Each text's own | The files themselves name the packages |

No image, font, audio, video or native binary asset is tracked in the backend source tree. Placeholder webhook URLs are
configuration examples, not copied credentials or protected assets. The sensor bridge is a separate program that reaches the
backend over HTTP only.

**Conclusion.** The Apache-2.0 text required for the adapted Supabase configuration is included, every referenced publisher
image has a name, version, licence and upstream entry, and the original repository MIT license remains separate. No
unresolved provenance item blocks this public template release. The published images were read on the date in "Published images".
Future vendored code, images, assets or binaries need a new review; this record is not blanket approval.
