#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
"""Smoke-test a Locus image's builds role as docker-compose.yml's locus service serves it.

Starts the image with the locus service's own settings and a home's file
(docker-compose.yml, layered with tests/builder-image/compose.builds.yml
for the image, the folder of homes and a loopback port), then drives the build
wire, signed as that home by tests/builder-image/stack.py, through a reagent's
life: a Rust build of a
crate with its own WIT and the image's cyfr:host that streams its progress,
answers reagent.wasm with the WIT it was built against and resolves its
Cargo.lock, a dependency added beside the old lock (refused by
`--locked`), the same without a lock (resolved anew), a locked rebuild, a
compiler error that reports its diagnostics, and a tincture build from its lockfile through npm and
Vite; no process of a build uid may be left running and no build home may
remain. A request at another protocol version is
refused naming both ends' versions, and one signed with another key and one of
a home that has no file here are refused as unauthorized, with nothing started
for any of them. Then,
with a 15 s build deadline, a build that outlives it, having started a
daemon that ignores SIGTERM, is refused as timed out with nothing of it
left.

Usage: scripts/builder-smoke.py IMAGE
"""

import json
import os
import secrets
import shutil
import sys
import tempfile
import threading
import time

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "tests", "builder-image"))

from stack import (  # noqa: E402
    REAGENT, REAGENT_LIB_RS, VERSION, Stack, brief, diagnostics, expect, output_bytes, output_file, tincture,
)

# On the path once stack.py is loaded.
import imagesuite  # noqa: E402

# The lockfile `npm install --package-lock-only` writes for TINCTURE's
# package.json, one package a line: a tincture builds only from its
# lockfile, and `npm ci` installs exactly these from the npm registry.
# Changing the package's dependencies means regenerating these lines.
TINCTURE_PACKAGES = {
    "node_modules/@oxc-project/types": {"version":"0.160.0","resolved":"https://registry.npmjs.org/@oxc-project/types/-/types-0.160.0.tgz","integrity":"sha512-gw4k9syEmnckbOgw2A2FU1TBDdX9hfwV9jEn/uio65pguPzwWiXQS3OIJDMEhv9m06tj9XiEe6RoD0YA+LgreA==","dev":True,"license":"MIT","funding":{"url":"https://github.com/sponsors/oxc-project"}},
    "node_modules/@rolldown/binding-android-arm-eabi": {"version":"1.3.4","resolved":"https://registry.npmjs.org/@rolldown/binding-android-arm-eabi/-/binding-android-arm-eabi-1.3.4.tgz","integrity":"sha512-xCW8CkL/ualx/SbYqeG9iK87lJCZGDQ0soE+kaORJ0Bd+pHALyE4qK7BStmEAyYWLEzZ3/biSIpA6/7GDFvzIg==","cpu":["arm"],"dev":True,"license":"MIT","optional":True,"os":["android"],"engines":{"node":"^20.19.0 || >=22.12.0"}},
    "node_modules/@rolldown/binding-android-arm64": {"version":"1.3.4","resolved":"https://registry.npmjs.org/@rolldown/binding-android-arm64/-/binding-android-arm64-1.3.4.tgz","integrity":"sha512-5lifIO+b/prcM9sx/bkPN4w6UEToEfQ3gjhx0+0neuL+dkYskI792CfAq03T51jc8JFcaYXs2hi3l8RjiH/VWQ==","cpu":["arm64"],"dev":True,"license":"MIT","optional":True,"os":["android"],"engines":{"node":"^20.19.0 || >=22.12.0"}},
    "node_modules/@rolldown/binding-darwin-arm64": {"version":"1.3.4","resolved":"https://registry.npmjs.org/@rolldown/binding-darwin-arm64/-/binding-darwin-arm64-1.3.4.tgz","integrity":"sha512-RCgxTI4AJQxhVF//BI3ImQOsXTHrF4Eg+f99jBy8WoETA2kSEGFxpnrVmW0leQq/2aBR4R5AC6csmy3rc66e3Q==","cpu":["arm64"],"dev":True,"license":"MIT","optional":True,"os":["darwin"],"engines":{"node":"^20.19.0 || >=22.12.0"}},
    "node_modules/@rolldown/binding-darwin-x64": {"version":"1.3.4","resolved":"https://registry.npmjs.org/@rolldown/binding-darwin-x64/-/binding-darwin-x64-1.3.4.tgz","integrity":"sha512-zNPJVVPUaDEj+L0lImoK3rFv2b+Z5gNijI6DWu/fcD3/1TfmRXKb9ZyxbSN+2AhlctqjbNzUvCsMa+EBhnEM4Q==","cpu":["x64"],"dev":True,"license":"MIT","optional":True,"os":["darwin"],"engines":{"node":"^20.19.0 || >=22.12.0"}},
    "node_modules/@rolldown/binding-freebsd-x64": {"version":"1.3.4","resolved":"https://registry.npmjs.org/@rolldown/binding-freebsd-x64/-/binding-freebsd-x64-1.3.4.tgz","integrity":"sha512-upP6g7ZIRy5by1RDQ/EphHIdJ5xK0eUD7sUgfZFWJ49s4XdbYsIvIlAPtrFpayR70Hhf9J22lb4Pm8/9FhrZmg==","cpu":["x64"],"dev":True,"license":"MIT","optional":True,"os":["freebsd"],"engines":{"node":"^20.19.0 || >=22.12.0"}},
    "node_modules/@rolldown/binding-linux-arm-gnueabihf": {"version":"1.3.4","resolved":"https://registry.npmjs.org/@rolldown/binding-linux-arm-gnueabihf/-/binding-linux-arm-gnueabihf-1.3.4.tgz","integrity":"sha512-SAX5C5+poMLCxu8dkPF6h5yst40rkzs+9Y3cbPn2OFSydmHjAEprrGi64zGgnYyPIVZfdGUFqJ2fJbfbnHI+mA==","cpu":["arm"],"dev":True,"license":"MIT","optional":True,"os":["linux"],"engines":{"node":"^20.19.0 || >=22.12.0"}},
    "node_modules/@rolldown/binding-linux-arm64-gnu": {"version":"1.3.4","resolved":"https://registry.npmjs.org/@rolldown/binding-linux-arm64-gnu/-/binding-linux-arm64-gnu-1.3.4.tgz","integrity":"sha512-nwHqdlRZS6GWBef3dG5/pMY6RNTBBUjj7s0Da+m6xsFpe7jx6IC46SLZcCu8f46JOfCovZmwnrz51EzGE+7Fyw==","cpu":["arm64"],"dev":True,"libc":["glibc"],"license":"MIT","optional":True,"os":["linux"],"engines":{"node":"^20.19.0 || >=22.12.0"}},
    "node_modules/@rolldown/binding-linux-arm64-musl": {"version":"1.3.4","resolved":"https://registry.npmjs.org/@rolldown/binding-linux-arm64-musl/-/binding-linux-arm64-musl-1.3.4.tgz","integrity":"sha512-Gr78X2ur/AgLCkmZgHffk/FerIX8S5zb/eII4bCcvJo0ANzeXhTShahdNbpnY6bpiszIAgIfiuKS9ziziWsamw==","cpu":["arm64"],"dev":True,"libc":["musl"],"license":"MIT","optional":True,"os":["linux"],"engines":{"node":"^20.19.0 || >=22.12.0"}},
    "node_modules/@rolldown/binding-linux-ppc64-gnu": {"version":"1.3.4","resolved":"https://registry.npmjs.org/@rolldown/binding-linux-ppc64-gnu/-/binding-linux-ppc64-gnu-1.3.4.tgz","integrity":"sha512-o9Wcn8nWrsQasaBRYM4d//FwhlBsTJYWkPVlhlt6FwzpwEoovY4IopRZjk5Fq3+ntRuSDORJjF/nA8sFeF2q6w==","cpu":["ppc64"],"dev":True,"libc":["glibc"],"license":"MIT","optional":True,"os":["linux"],"engines":{"node":"^20.19.0 || >=22.12.0"}},
    "node_modules/@rolldown/binding-linux-s390x-gnu": {"version":"1.3.4","resolved":"https://registry.npmjs.org/@rolldown/binding-linux-s390x-gnu/-/binding-linux-s390x-gnu-1.3.4.tgz","integrity":"sha512-UDWu4jkVcx2kiBKm3Ec//4lVCbeTWj8gmJ9SyLWCdLWtTlyq7fQVeVV/14nXvRtSLErvJ2+yA/Ux5taS31Y17Q==","cpu":["s390x"],"dev":True,"libc":["glibc"],"license":"MIT","optional":True,"os":["linux"],"engines":{"node":"^20.19.0 || >=22.12.0"}},
    "node_modules/@rolldown/binding-linux-x64-gnu": {"version":"1.3.4","resolved":"https://registry.npmjs.org/@rolldown/binding-linux-x64-gnu/-/binding-linux-x64-gnu-1.3.4.tgz","integrity":"sha512-W9mGtTa0w4fWh8RLMNPyaEhhcuqUfO07Q4I1bBc4PDMNg7gQSw0yPQNQ3D0qwbkXwxbyL4YrIzc8n6k1vuFExQ==","cpu":["x64"],"dev":True,"libc":["glibc"],"license":"MIT","optional":True,"os":["linux"],"engines":{"node":"^20.19.0 || >=22.12.0"}},
    "node_modules/@rolldown/binding-linux-x64-musl": {"version":"1.3.4","resolved":"https://registry.npmjs.org/@rolldown/binding-linux-x64-musl/-/binding-linux-x64-musl-1.3.4.tgz","integrity":"sha512-8B+ofyQZ7/aCmkqnyMonPr5zKLqMVNczhRGFNtdIuItiwNn8iQWJawMq2E58r7bxD1XEbtRRsULY/eCWwZQ01Q==","cpu":["x64"],"dev":True,"libc":["musl"],"license":"MIT","optional":True,"os":["linux"],"engines":{"node":"^20.19.0 || >=22.12.0"}},
    "node_modules/@rolldown/binding-openharmony-arm64": {"version":"1.3.4","resolved":"https://registry.npmjs.org/@rolldown/binding-openharmony-arm64/-/binding-openharmony-arm64-1.3.4.tgz","integrity":"sha512-TlD0FSZaC7o2B4NCe9V5N11ugTnhzTM9ksj4sgRLvrKosDzjEkvlsTX3ehkw4ZlPv8AADimZZTvJGEa16pfXug==","cpu":["arm64"],"dev":True,"license":"MIT","optional":True,"os":["openharmony"],"engines":{"node":"^20.19.0 || >=22.12.0"}},
    "node_modules/@rolldown/binding-wasm32-wasi": {"version":"1.3.4","resolved":"https://registry.npmjs.org/@rolldown/binding-wasm32-wasi/-/binding-wasm32-wasi-1.3.4.tgz","integrity":"sha512-jwO8P3o53ygo7b5061B7BeaJ1BGv3BKZ6jroFdw/01qWry7Z+qNBlDvulzbTle5s/A0Fc1FRgsTxrke9DvsSbA==","cpu":["wasm32"],"dev":True,"license":"MIT","optional":True,"dependencies":{"@oxc-project/types":"0.160.0"},"engines":{"node":"^20.19.0 || ^22.13.0 || >=23.5.0"}},
    "node_modules/@rolldown/binding-win32-arm64-msvc": {"version":"1.3.4","resolved":"https://registry.npmjs.org/@rolldown/binding-win32-arm64-msvc/-/binding-win32-arm64-msvc-1.3.4.tgz","integrity":"sha512-8adGMrNtrdzi2WD1ozhYapER59gD8Q/DV6SCKJlyG2HqULPdeQUBvMa33lTsiEYwIqTZUaIU2MmvPp5f1wbtXA==","cpu":["arm64"],"dev":True,"license":"MIT","optional":True,"os":["win32"],"engines":{"node":"^20.19.0 || >=22.12.0"}},
    "node_modules/@rolldown/binding-win32-x64-msvc": {"version":"1.3.4","resolved":"https://registry.npmjs.org/@rolldown/binding-win32-x64-msvc/-/binding-win32-x64-msvc-1.3.4.tgz","integrity":"sha512-rIMjtESdXJCIoOiUTroQ1Y1rjVDZkuUVRUxs3APX2vNv175D7TDWvzdELiIhzGq9cUNUFat+co+PTmPHPqSREg==","cpu":["x64"],"dev":True,"license":"MIT","optional":True,"os":["win32"],"engines":{"node":"^20.19.0 || >=22.12.0"}},
    "node_modules/@rolldown/pluginutils": {"version":"1.1.1","resolved":"https://registry.npmjs.org/@rolldown/pluginutils/-/pluginutils-1.1.1.tgz","integrity":"sha512-glFIJDvLNDtJhT9qrMFWLPbvS+skxgt4L0K8Ei2YtnhPysAJnsI7nyxSJxKj4ADeKX0OLjC4ntRkwpLOoS3rwA==","dev":True,"license":"MIT"},
    "node_modules/detect-libc": {"version":"2.1.2","resolved":"https://registry.npmjs.org/detect-libc/-/detect-libc-2.1.2.tgz","integrity":"sha512-Btj2BOOO83o3WyH59e8MgXsxEQVcarkUOpEYrubB0urwnN10yQ364rsiByU11nZlqWYZm05i/of7io4mzihBtQ==","dev":True,"license":"Apache-2.0","engines":{"node":">=8"}},
    "node_modules/fdir": {"version":"6.5.0","resolved":"https://registry.npmjs.org/fdir/-/fdir-6.5.0.tgz","integrity":"sha512-tIbYtZbucOs0BRGqPJkshJUYdL+SDH7dVM8gjy+ERp3WAUjLEFJE+02kanyHtwjWOnwrKYBiwAmM0p4kLJAnXg==","dev":True,"license":"MIT","engines":{"node":">=12.0.0"},"peerDependencies":{"picomatch":"^3 || ^4"},"peerDependenciesMeta":{"picomatch":{"optional":True}}},
    "node_modules/fsevents": {"version":"2.3.3","resolved":"https://registry.npmjs.org/fsevents/-/fsevents-2.3.3.tgz","integrity":"sha512-5xoDfX+fL7faATnagmWPpbFtwh/R77WmMMqqHGS65C3vvB0YHrgF+B1YmZ3441tMj5n63k0212XNoJwzlhffQw==","dev":True,"hasInstallScript":True,"license":"MIT","optional":True,"os":["darwin"],"engines":{"node":"^8.16.0 || ^10.6.0 || >=11.0.0"}},
    "node_modules/lightningcss": {"version":"1.33.0","resolved":"https://registry.npmjs.org/lightningcss/-/lightningcss-1.33.0.tgz","integrity":"sha512-WkUDrojuJs0xkgGf2udWxa3yGBRxPtxUkB79i6aCZLRgc7PM8fZe9TosfPDcvEpQZbuFASnHYmRLBLUbmLOIIA==","dev":True,"license":"MPL-2.0","dependencies":{"detect-libc":"^2.0.3"},"engines":{"node":">= 12.0.0"},"funding":{"type":"opencollective","url":"https://opencollective.com/parcel"},"optionalDependencies":{"lightningcss-android-arm64":"1.33.0","lightningcss-darwin-arm64":"1.33.0","lightningcss-darwin-x64":"1.33.0","lightningcss-freebsd-x64":"1.33.0","lightningcss-linux-arm-gnueabihf":"1.33.0","lightningcss-linux-arm64-gnu":"1.33.0","lightningcss-linux-arm64-musl":"1.33.0","lightningcss-linux-x64-gnu":"1.33.0","lightningcss-linux-x64-musl":"1.33.0","lightningcss-win32-arm64-msvc":"1.33.0","lightningcss-win32-x64-msvc":"1.33.0"}},
    "node_modules/lightningcss-android-arm64": {"version":"1.33.0","resolved":"https://registry.npmjs.org/lightningcss-android-arm64/-/lightningcss-android-arm64-1.33.0.tgz","integrity":"sha512-gEpRTalKdosp4Bb8qWtc2iOgE5SeIHlpS1up9bFq2wAyYhl1UdTObYiHe98zEM9SQvSoqQZ1IQD0JNpg3Ml5pg==","cpu":["arm64"],"dev":True,"license":"MPL-2.0","optional":True,"os":["android"],"engines":{"node":">= 12.0.0"},"funding":{"type":"opencollective","url":"https://opencollective.com/parcel"}},
    "node_modules/lightningcss-darwin-arm64": {"version":"1.33.0","resolved":"https://registry.npmjs.org/lightningcss-darwin-arm64/-/lightningcss-darwin-arm64-1.33.0.tgz","integrity":"sha512-Sciaz8eenNTKn9b3t7+xr0ipTp9YxKQY4npwQ3mrRuL0BAVHBLyZxofhaKBAVtzmtRZ/zTyo0/to4B1uWG/Djg==","cpu":["arm64"],"dev":True,"license":"MPL-2.0","optional":True,"os":["darwin"],"engines":{"node":">= 12.0.0"},"funding":{"type":"opencollective","url":"https://opencollective.com/parcel"}},
    "node_modules/lightningcss-darwin-x64": {"version":"1.33.0","resolved":"https://registry.npmjs.org/lightningcss-darwin-x64/-/lightningcss-darwin-x64-1.33.0.tgz","integrity":"sha512-Z5UPAxzrjlWNNyGy6i65cJzzvgJ5D3T6wMvs+gWpY9d7qRhANrxqAp6LhxIgZhWEw18RfJTGcRxjuLIBr+m8XQ==","cpu":["x64"],"dev":True,"license":"MPL-2.0","optional":True,"os":["darwin"],"engines":{"node":">= 12.0.0"},"funding":{"type":"opencollective","url":"https://opencollective.com/parcel"}},
    "node_modules/lightningcss-freebsd-x64": {"version":"1.33.0","resolved":"https://registry.npmjs.org/lightningcss-freebsd-x64/-/lightningcss-freebsd-x64-1.33.0.tgz","integrity":"sha512-QQM/Ti/hQajJwCY+RiWuCZ9sdtI/XQk7nDK5vC8kkdwixezOlDgvDx7+RT+QjK6FcFT4MpsuoBnHIo/O3StRRg==","cpu":["x64"],"dev":True,"license":"MPL-2.0","optional":True,"os":["freebsd"],"engines":{"node":">= 12.0.0"},"funding":{"type":"opencollective","url":"https://opencollective.com/parcel"}},
    "node_modules/lightningcss-linux-arm-gnueabihf": {"version":"1.33.0","resolved":"https://registry.npmjs.org/lightningcss-linux-arm-gnueabihf/-/lightningcss-linux-arm-gnueabihf-1.33.0.tgz","integrity":"sha512-N7FVBe6iS24MlM6R/4RBTxGhQheZGs7tiQ9U32UtF75NzP5Q7xWPRqLBCKxlRQRk3rY1jCIPLzx7WzOhuUIRLQ==","cpu":["arm"],"dev":True,"license":"MPL-2.0","optional":True,"os":["linux"],"engines":{"node":">= 12.0.0"},"funding":{"type":"opencollective","url":"https://opencollective.com/parcel"}},
    "node_modules/lightningcss-linux-arm64-gnu": {"version":"1.33.0","resolved":"https://registry.npmjs.org/lightningcss-linux-arm64-gnu/-/lightningcss-linux-arm64-gnu-1.33.0.tgz","integrity":"sha512-j2v/itmy4HlNxlc6voKXYgBqNi0Ng2LShg4z7GufpEgs05P+2suBVyi9I6YHq5uoVFx9ETin3eCEhLVyXGQnKg==","cpu":["arm64"],"dev":True,"libc":["glibc"],"license":"MPL-2.0","optional":True,"os":["linux"],"engines":{"node":">= 12.0.0"},"funding":{"type":"opencollective","url":"https://opencollective.com/parcel"}},
    "node_modules/lightningcss-linux-arm64-musl": {"version":"1.33.0","resolved":"https://registry.npmjs.org/lightningcss-linux-arm64-musl/-/lightningcss-linux-arm64-musl-1.33.0.tgz","integrity":"sha512-yiO5ROMuYQgXbC60yjZU5CYSFZGKXL0HFATXt9mHJn1+zW55oCtMI9NfcVhYLMFDL7gV7oBPon/EmMMGg2OvtQ==","cpu":["arm64"],"dev":True,"libc":["musl"],"license":"MPL-2.0","optional":True,"os":["linux"],"engines":{"node":">= 12.0.0"},"funding":{"type":"opencollective","url":"https://opencollective.com/parcel"}},
    "node_modules/lightningcss-linux-x64-gnu": {"version":"1.33.0","resolved":"https://registry.npmjs.org/lightningcss-linux-x64-gnu/-/lightningcss-linux-x64-gnu-1.33.0.tgz","integrity":"sha512-ar+Ju7LmcN0Jo4FpL4hpFybwNG9/3A/Br5KW2n2jyODg3MEZXaDYADdemoNS+BDNfMgKvylJLj4S5tyRActuAg==","cpu":["x64"],"dev":True,"libc":["glibc"],"license":"MPL-2.0","optional":True,"os":["linux"],"engines":{"node":">= 12.0.0"},"funding":{"type":"opencollective","url":"https://opencollective.com/parcel"}},
    "node_modules/lightningcss-linux-x64-musl": {"version":"1.33.0","resolved":"https://registry.npmjs.org/lightningcss-linux-x64-musl/-/lightningcss-linux-x64-musl-1.33.0.tgz","integrity":"sha512-RYiYbkokw0trfKqqzfF55lginwEPrD3OJDfTuJzFs1MK6iFnDenaz1fqLLtX4ITG3OktJQXOeTaw1awrBAlZPw==","cpu":["x64"],"dev":True,"libc":["musl"],"license":"MPL-2.0","optional":True,"os":["linux"],"engines":{"node":">= 12.0.0"},"funding":{"type":"opencollective","url":"https://opencollective.com/parcel"}},
    "node_modules/lightningcss-win32-arm64-msvc": {"version":"1.33.0","resolved":"https://registry.npmjs.org/lightningcss-win32-arm64-msvc/-/lightningcss-win32-arm64-msvc-1.33.0.tgz","integrity":"sha512-1K+MPfLSFVpphzpdbfkhlWk6wBrTObBzS2T6db10PNOZgR9GoVsAWzwNyuhUYYbTp23j+4RrncfujZ4uAzXvwA==","cpu":["arm64"],"dev":True,"license":"MPL-2.0","optional":True,"os":["win32"],"engines":{"node":">= 12.0.0"},"funding":{"type":"opencollective","url":"https://opencollective.com/parcel"}},
    "node_modules/lightningcss-win32-x64-msvc": {"version":"1.33.0","resolved":"https://registry.npmjs.org/lightningcss-win32-x64-msvc/-/lightningcss-win32-x64-msvc-1.33.0.tgz","integrity":"sha512-OlEICDx/Xl0FqSp4bry8zFnCvGpig3Gl4gCquvYwHuqJKEC1+n9NgDniFvqHGmMv1ZkqDJrDqKKSykTDX+ehuA==","cpu":["x64"],"dev":True,"license":"MPL-2.0","optional":True,"os":["win32"],"engines":{"node":">= 12.0.0"},"funding":{"type":"opencollective","url":"https://opencollective.com/parcel"}},
    "node_modules/nanoid": {"version":"3.3.20","resolved":"https://registry.npmjs.org/nanoid/-/nanoid-3.3.20.tgz","integrity":"sha512-uKdg2G3GNCKQn9byYOpxbGqrT2fGO5KRt5J/8b3pok8rT6qxGWF6hxMyJiEYtAf+FVyYuD9hRaDqX5uPFYJ4ZQ==","dev":True,"funding":[{"type":"github","url":"https://github.com/sponsors/ai"}],"license":"MIT","bin":{"nanoid":"bin/nanoid.cjs"},"engines":{"node":"^10 || ^12 || ^13.7 || ^14 || >=15.0.1"}},
    "node_modules/napi-windows-process-start-time": {"version":"0.1.0","resolved":"https://registry.npmjs.org/napi-windows-process-start-time/-/napi-windows-process-start-time-0.1.0.tgz","integrity":"sha512-zHxhzKsIFu3elch3eFw69WEUGc79DFhbc3nD/WEOzWL/pFFLZRW13EHnuO0c+0YjncE5uCaS9ICHxOBXkb6vPw==","cpu":["x64","arm64"],"dev":True,"license":"MIT","optional":True,"os":["win32"],"engines":{"node":">=20"}},
    "node_modules/picocolors": {"version":"1.1.1","resolved":"https://registry.npmjs.org/picocolors/-/picocolors-1.1.1.tgz","integrity":"sha512-xceH2snhtb5M9liqDsmEw56le376mTZkEX/jEb/RxNFyegNul7eNslCXP9FDj/Lcu0X8KEyMceP2ntpaHrDEVA==","dev":True,"license":"ISC"},
    "node_modules/picomatch": {"version":"4.0.7","resolved":"https://registry.npmjs.org/picomatch/-/picomatch-4.0.7.tgz","integrity":"sha512-qcJu88Q2IWqJsDD529JKMdwGm/dvInW4HvQnRwiH9JtihJvzGOscDtHE3x1pBKeUOTysQ8kVmLnJ2kJu7yhcGA==","dev":True,"license":"MIT","engines":{"node":">=12"},"funding":{"url":"https://github.com/sponsors/jonschlinkert"}},
    "node_modules/postcss": {"version":"8.5.34","resolved":"https://registry.npmjs.org/postcss/-/postcss-8.5.34.tgz","integrity":"sha512-P1Qzj0XXZjMda74C7qiVnBG90UKNbyNUAOeQRBW8X63RsIMV57gevRqjnkELdwtZ/S2/uQFksJhmwuN8xShLPw==","dev":True,"funding":[{"type":"opencollective","url":"https://opencollective.com/postcss/"},{"type":"tidelift","url":"https://tidelift.com/funding/github/npm/postcss"},{"type":"github","url":"https://github.com/sponsors/ai"}],"license":"MIT","dependencies":{"nanoid":"^3.3.20","picocolors":"^1.1.1","source-map-js":"^1.2.4"},"engines":{"node":"^10 || ^12 || >=14"}},
    "node_modules/rolldown": {"version":"1.3.4","resolved":"https://registry.npmjs.org/rolldown/-/rolldown-1.3.4.tgz","integrity":"sha512-p2rq4bfBmF0M6yaR8+A89fbkBQynZI2fxUW4G07eq9kpctAkpo7q5BZ4X4Mo4XZ7HHROu33cX9PeopUFN6u+2Q==","dev":True,"license":"MIT","dependencies":{"@oxc-project/types":"=0.160.0","@rolldown/pluginutils":"^1.0.0"},"bin":{"rolldown":"bin/cli.mjs"},"engines":{"node":"^20.19.0 || >=22.12.0"},"optionalDependencies":{"@rolldown/binding-android-arm-eabi":"1.3.4","@rolldown/binding-android-arm64":"1.3.4","@rolldown/binding-darwin-arm64":"1.3.4","@rolldown/binding-darwin-x64":"1.3.4","@rolldown/binding-freebsd-x64":"1.3.4","@rolldown/binding-linux-arm-gnueabihf":"1.3.4","@rolldown/binding-linux-arm64-gnu":"1.3.4","@rolldown/binding-linux-arm64-musl":"1.3.4","@rolldown/binding-linux-ppc64-gnu":"1.3.4","@rolldown/binding-linux-s390x-gnu":"1.3.4","@rolldown/binding-linux-x64-gnu":"1.3.4","@rolldown/binding-linux-x64-musl":"1.3.4","@rolldown/binding-openharmony-arm64":"1.3.4","@rolldown/binding-wasm32-wasi":"1.3.4","@rolldown/binding-win32-arm64-msvc":"1.3.4","@rolldown/binding-win32-x64-msvc":"1.3.4"}},
    "node_modules/source-map-js": {"version":"1.3.0","resolved":"https://registry.npmjs.org/source-map-js/-/source-map-js-1.3.0.tgz","integrity":"sha512-pdUVfIWcK0kCgK831ibqkZDcL7I9zljjOu0TQFnA+fiQ6y1CYqYB7RkTOHHO45FGMg5P/Mvk/+4ToQ7gAYAL5Q==","dev":True,"license":"BSD-3-Clause","engines":{"node":">=6.0.0"}},
    "node_modules/tinyglobby": {"version":"0.2.17","resolved":"https://registry.npmjs.org/tinyglobby/-/tinyglobby-0.2.17.tgz","integrity":"sha512-wXR/dYpcqKmfWpEdZjiKJOwCNFndD0DMnrW/cYjVGttEkBfVgcLFHoNrlj47mjOVic9yyNu65alsgF4NQyTa2g==","dev":True,"license":"MIT","dependencies":{"fdir":"^6.5.0","picomatch":"^4.0.4"},"engines":{"node":">=12.0.0"},"funding":{"url":"https://github.com/sponsors/SuperchupuDev"}},
    "node_modules/vite": {"version":"8.4.1","resolved":"https://registry.npmjs.org/vite/-/vite-8.4.1.tgz","integrity":"sha512-2bl8n3+GkKBKQQR8CZC+t+3NvjWCBNh9S0Dbfu7hr7+Jjeg71jcZk7uKF6mo8GZXjIws+Nl6jhvAfHUO320VuQ==","dev":True,"license":"MIT","dependencies":{"lightningcss":"^1.33.0","picomatch":"^4.0.7","postcss":"^8.5.34","rolldown":"~1.3.4","tinyglobby":"^0.2.17"},"bin":{"vite":"bin/vite.js"},"engines":{"node":"^20.19.0 || >=22.12.0"},"funding":{"url":"https://github.com/vitejs/vite?sponsor=1"},"optionalDependencies":{"fsevents":"~2.3.3","napi-windows-process-start-time":"^0.1.0"},"peerDependencies":{"@types/node":"^20.19.0 || >=22.12.0","@vitejs/devtools":"^0.7.1 || ^0.8.0","esbuild":"^0.27.0 || ^0.28.0","jiti":">=1.21.0","less":"^4.0.0","sass":"^1.70.0","sass-embedded":"^1.70.0","stylus":">=0.54.8","sugarss":"^5.0.0","terser":"^5.16.0","tsx":"^4.8.1","yaml":"^2.4.2"},"peerDependenciesMeta":{"@types/node":{"optional":True},"@vitejs/devtools":{"optional":True},"esbuild":{"optional":True},"jiti":{"optional":True},"less":{"optional":True},"sass":{"optional":True},"sass-embedded":{"optional":True},"stylus":{"optional":True},"sugarss":{"optional":True},"terser":{"optional":True},"tsx":{"optional":True},"yaml":{"optional":True}}},
}

TINCTURE = {
    "package.json": """{"name": "smoke-tincture", "private": true, "version": "0.0.1", "type": "module",
 "scripts": {"build": "vite build"}, "devDependencies": {"vite": "^8.3.4"}}""",
    "package-lock.json": json.dumps({
        "name": "smoke-tincture", "version": "0.0.1", "lockfileVersion": 3, "requires": True,
        "packages": {
            "": {"name": "smoke-tincture", "version": "0.0.1", "devDependencies": {"vite": "^8.3.4"}},
            **TINCTURE_PACKAGES,
        },
    }),
    "index.html": '<!doctype html><html><body><div id="app"></div>'
    '<script type="module" src="/src/main.js"></script></body></html>\n',
    "src/main.js": 'document.getElementById("app").textContent = "smoke";\n',
}


def builds_source(stack, path=None):
    """What `cyfr-locus builds-sources` prints in the image: the paths of the files the builds role gives a build
    whose sources carry none, or with `path` that file, as the role lays it in the build's crate."""
    result = stack.exec("cyfr-locus builds-sources" + (f" {path}" if path else ""))
    expect(result.returncode == 0 and result.stdout, f"the image prints the builds role's {path or 'sources'}",
           result.stdout + result.stderr)
    return result.stdout


def cargo_toml(stack):
    """The Cargo.toml the builds role writes for a Rust build whose sources carry none."""
    return builds_source(stack, "Cargo.toml")


def host_wit(stack):
    """The image's own cyfr:host WIT, by its path in a reagent's crate, as the builds role lays it out."""
    paths = [path for path in builds_source(stack).splitlines() if path.startswith("wit/")]
    expect(paths and all(path.startswith("wit/deps/cyfr-host/") and path.endswith(".wit") for path in paths),
           "the image's cyfr:host WIT lies under wit/deps/cyfr-host/", paths)
    return {path: builds_source(stack, path) for path in paths}


def main(image):
    empty = tempfile.mkdtemp(prefix=os.environ.get("PROOF_RUN_PREFIX", "") + "builds-smoke-")
    stack = Stack("builds-smoke", image, empty)
    try:
        stack.up()
        expect(stack.health.get("version") == VERSION and all(t["available"] for t in stack.health["toolchains"].values()),
               "the service answers the wire's health operation with both toolchains available", stack.health)
        manifest = cargo_toml(stack)

        sources = {**REAGENT, "Cargo.toml": manifest}
        wit = {path: text for path, text in {**REAGENT, **host_wit(stack)}.items() if path.startswith("wit/")}
        http_status, progress, answer = stack.build_lines(sources, "rust", "reagent")
        expect(http_status == 200 and answer["type"] == "result" and (output_bytes(answer, "reagent.wasm") or b"").startswith(b"\0asm"),
               "a Rust reagent builds in the image", brief(answer))
        outputs = sorted((answer.get("files") or {}).keys())
        expect(outputs == sorted(["reagent.wasm", "Cargo.lock", *wit]) and all(output_file(answer, path) == text for path, text in wit.items()),
               "its outputs are reagent.wasm, its Cargo.lock and the WIT it was built against: its own and the image's cyfr:host",
               outputs)
        stages = [line.get("stage") for line in progress]
        expect(all(line.get("type") == "progress" and line.get("version") == VERSION for line in progress)
               and stages[:2] == ["preparing", "compiling"] and "output" in stages and "validating" in stages,
               "its answer streams the build's progress before the one terminal line", stages)
        lock = output_file(answer, "Cargo.lock") or ""
        expect('name = "wit-bindgen"\nversion = "0.64.0"\n' in lock, "the build resolves and returns its Cargo.lock", brief(answer))

        widened = manifest.replace("[dependencies]\n", '[dependencies]\nsmallvec = "1"\n', 1)
        status, answer = stack.build({**sources, "Cargo.toml": widened, "Cargo.lock": lock}, "rust", "reagent")
        expect(status == 422 and answer.get("class") == "failed" and "status" in answer["reason"] and "--locked" in diagnostics(answer),
               "a dependency the lock does not cover is refused", brief(answer))

        status, answer = stack.build({**sources, "Cargo.toml": widened}, "rust", "reagent")
        resolved = output_file(answer, "Cargo.lock") or ""
        expect(status == 200 and 'name = "smallvec"' in resolved, "without its lock it resolves one that covers the dependency", brief(answer))

        status, answer = stack.build({**sources, "Cargo.toml": widened, "Cargo.lock": resolved}, "rust", "reagent")
        expect(status == 200 and output_file(answer, "Cargo.lock") == resolved, "a locked rebuild keeps its lock", brief(answer))

        broken = {**sources, "src/lib.rs": REAGENT_LIB_RS.replace("input\n", "input +\n")}
        status, answer = stack.build(broken, "rust", "reagent")
        expect(status == 422 and answer.get("class") == "failed" and "error" in diagnostics(answer).lower() and "lib.rs" in diagnostics(answer),
               "a compiler error reports its diagnostics", brief(answer))

        status, answer = stack.build(TINCTURE, "javascript", "tincture")
        expect(status == 200 and output_file(answer, "index.html"), "a tincture builds through npm and Vite", brief(answer))

        expect(stack.pool_processes() == [], "no process of a build uid outlives its build", stack.pool_processes())
        expect(stack.homes() == [], "no build home outlives its build", stack.homes())
        logs = stack.logs()
        expect("quarantined" not in logs and "outlived retirement" not in logs, "every build uid was retired clean", logs)

        test_refusals(stack, sources)
        test_deadline(stack)
    finally:
        stack.down()
        shutil.rmtree(empty, ignore_errors=True)


def test_refusals(stack, sources):
    http_status, _progress, answer = stack.build_lines(sources, "rust", "reagent", version=VERSION + 1)
    expect(http_status == 409 and answer.get("class") == "protocol_mismatch"
           and answer["reason"] == {"builder": VERSION, "client": VERSION + 1},
           "a request at another protocol version is refused naming both ends' versions", answer)

    http_status, _progress, answer = stack.build_lines(sources, "rust", "reagent", key=secrets.token_bytes(32))
    expect(http_status == 401 and answer.get("class") == "unauthorized" and answer["reason"] == "bad_mac",
           "a request signed with another key is refused as unauthorized", answer)

    http_status, _progress, answer = stack.build_lines(sources, "rust", "reagent", home=imagesuite.Home())
    expect(http_status == 401 and answer.get("class") == "unauthorized" and answer["reason"] == "unknown_home",
           "a request of a home this Locus has no file of is refused as unauthorized", answer)

    expect(stack.pool_processes() == [] and stack.homes() == [], "nothing was started for a refused request", stack.pool_processes())


def test_deadline(stack):
    stack.up(timeout_ms=15_000)
    overrun = tincture("setsid sh -c \"trap '' TERM; exec sleep 1000\" </dev/null >/dev/null 2>&1 &\nsleep 300\n")
    result = {}
    started = time.monotonic()
    worker = threading.Thread(target=lambda: result.update(answer=stack.build(overrun, "javascript", "tincture")))
    worker.start()

    daemon_seen = False
    while worker.is_alive():
        daemon_seen = daemon_seen or any("sleep 1000" in p["cmd"] for p in stack.pool_processes())
        time.sleep(0.5)
    worker.join()
    elapsed = time.monotonic() - started

    status, answer = result["answer"]
    expect(daemon_seen, "the overrunning build started its daemon under its uid")
    expect(status == 504 and answer.get("class") == "timeout" and answer["reason"] == {"budget_ms": 15_000} and elapsed < 60,
           "a build past its deadline is refused as timed out, naming its budget", {"elapsed": elapsed, "answer": brief(answer)})
    expect(stack.pool_processes() == [], "no process of it survives, its daemon included", stack.pool_processes())
    expect(stack.homes() == [], "its home is gone", stack.homes())


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    main(sys.argv[1])
