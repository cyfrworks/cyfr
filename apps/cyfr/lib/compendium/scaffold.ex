# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.Scaffold do
  @moduledoc """
  Scaffolds a new entry. A reagent starts from the one reagent template:
  its manifest, the Cargo.toml every reagent builds with
  (`Prima.CargoToml`), a WIT folder holding its own world, which includes
  CYFR's (`Prima.WIT.world/0`) and exports one plain-named interface,
  `api`, beside CYFR's WIT under `wit/deps/cyfr-host/` (`Prima.WIT`), and
  a `lib.rs` that implements it. A tincture starts from one of the frame's
  templates (`Compendium.tincture_templates/0`): vanilla HTML, JS and CSS,
  or Vite, or React on Vite, the built two with the lockfile their build
  installs from. The vanilla and React ones, the two a canvas is written
  on, hold the card pieces (`template_files/2`).

  Creates the standard layout under the athanor's
  `entries/local/{kind}/{name}/{version}/`.
  """

  alias Sanctum.{Context, Refusals}

  # A built template's npm packages, and the lockfile its build installs
  # from: a tincture builds only from its lockfile, so a scaffold that ships
  # a package manifest ships the lockfile that pins it. `@lock_packages` is
  # the `packages` object of the lockfile `npm install --package-lock-only`
  # writes for the React template's package manifest, one package a line;
  # the Vite template's lockfile is the closure of `vite` within it, which is
  # exactly what npm writes for a manifest that asks for `vite` alone.
  # Changing a version below means regenerating those lines from the new
  # manifest. The lockfile's name is the frame rules' (the scaffold test
  # holds it to `Compendium.Tincture.Rules.lockfile/0`).
  @lockfile "package-lock.json"

  @react_packages %{
    "dependencies" => %{"react" => "^19.1.0", "react-dom" => "^19.1.0"},
    "devDependencies" => %{
      "@types/react" => "^19.1.0",
      "@types/react-dom" => "^19.1.0",
      "@vitejs/plugin-react" => "^6.1.2",
      "typescript" => "^7.0.2",
      "vite" => "^8.3.4"
    }
  }

  @vite_packages %{"devDependencies" => %{"vite" => "^8.3.4"}}

  @lock_packages_json ~S"""
  {
  "node_modules/@oxc-project/types": {"version":"0.160.0","resolved":"https://registry.npmjs.org/@oxc-project/types/-/types-0.160.0.tgz","integrity":"sha512-gw4k9syEmnckbOgw2A2FU1TBDdX9hfwV9jEn/uio65pguPzwWiXQS3OIJDMEhv9m06tj9XiEe6RoD0YA+LgreA==","dev":true,"license":"MIT","funding":{"url":"https://github.com/sponsors/oxc-project"}},
  "node_modules/@rolldown/binding-android-arm-eabi": {"version":"1.3.4","resolved":"https://registry.npmjs.org/@rolldown/binding-android-arm-eabi/-/binding-android-arm-eabi-1.3.4.tgz","integrity":"sha512-xCW8CkL/ualx/SbYqeG9iK87lJCZGDQ0soE+kaORJ0Bd+pHALyE4qK7BStmEAyYWLEzZ3/biSIpA6/7GDFvzIg==","cpu":["arm"],"dev":true,"license":"MIT","optional":true,"os":["android"],"engines":{"node":"^20.19.0 || >=22.12.0"}},
  "node_modules/@rolldown/binding-android-arm64": {"version":"1.3.4","resolved":"https://registry.npmjs.org/@rolldown/binding-android-arm64/-/binding-android-arm64-1.3.4.tgz","integrity":"sha512-5lifIO+b/prcM9sx/bkPN4w6UEToEfQ3gjhx0+0neuL+dkYskI792CfAq03T51jc8JFcaYXs2hi3l8RjiH/VWQ==","cpu":["arm64"],"dev":true,"license":"MIT","optional":true,"os":["android"],"engines":{"node":"^20.19.0 || >=22.12.0"}},
  "node_modules/@rolldown/binding-darwin-arm64": {"version":"1.3.4","resolved":"https://registry.npmjs.org/@rolldown/binding-darwin-arm64/-/binding-darwin-arm64-1.3.4.tgz","integrity":"sha512-RCgxTI4AJQxhVF//BI3ImQOsXTHrF4Eg+f99jBy8WoETA2kSEGFxpnrVmW0leQq/2aBR4R5AC6csmy3rc66e3Q==","cpu":["arm64"],"dev":true,"license":"MIT","optional":true,"os":["darwin"],"engines":{"node":"^20.19.0 || >=22.12.0"}},
  "node_modules/@rolldown/binding-darwin-x64": {"version":"1.3.4","resolved":"https://registry.npmjs.org/@rolldown/binding-darwin-x64/-/binding-darwin-x64-1.3.4.tgz","integrity":"sha512-zNPJVVPUaDEj+L0lImoK3rFv2b+Z5gNijI6DWu/fcD3/1TfmRXKb9ZyxbSN+2AhlctqjbNzUvCsMa+EBhnEM4Q==","cpu":["x64"],"dev":true,"license":"MIT","optional":true,"os":["darwin"],"engines":{"node":"^20.19.0 || >=22.12.0"}},
  "node_modules/@rolldown/binding-freebsd-x64": {"version":"1.3.4","resolved":"https://registry.npmjs.org/@rolldown/binding-freebsd-x64/-/binding-freebsd-x64-1.3.4.tgz","integrity":"sha512-upP6g7ZIRy5by1RDQ/EphHIdJ5xK0eUD7sUgfZFWJ49s4XdbYsIvIlAPtrFpayR70Hhf9J22lb4Pm8/9FhrZmg==","cpu":["x64"],"dev":true,"license":"MIT","optional":true,"os":["freebsd"],"engines":{"node":"^20.19.0 || >=22.12.0"}},
  "node_modules/@rolldown/binding-linux-arm-gnueabihf": {"version":"1.3.4","resolved":"https://registry.npmjs.org/@rolldown/binding-linux-arm-gnueabihf/-/binding-linux-arm-gnueabihf-1.3.4.tgz","integrity":"sha512-SAX5C5+poMLCxu8dkPF6h5yst40rkzs+9Y3cbPn2OFSydmHjAEprrGi64zGgnYyPIVZfdGUFqJ2fJbfbnHI+mA==","cpu":["arm"],"dev":true,"license":"MIT","optional":true,"os":["linux"],"engines":{"node":"^20.19.0 || >=22.12.0"}},
  "node_modules/@rolldown/binding-linux-arm64-gnu": {"version":"1.3.4","resolved":"https://registry.npmjs.org/@rolldown/binding-linux-arm64-gnu/-/binding-linux-arm64-gnu-1.3.4.tgz","integrity":"sha512-nwHqdlRZS6GWBef3dG5/pMY6RNTBBUjj7s0Da+m6xsFpe7jx6IC46SLZcCu8f46JOfCovZmwnrz51EzGE+7Fyw==","cpu":["arm64"],"dev":true,"libc":["glibc"],"license":"MIT","optional":true,"os":["linux"],"engines":{"node":"^20.19.0 || >=22.12.0"}},
  "node_modules/@rolldown/binding-linux-arm64-musl": {"version":"1.3.4","resolved":"https://registry.npmjs.org/@rolldown/binding-linux-arm64-musl/-/binding-linux-arm64-musl-1.3.4.tgz","integrity":"sha512-Gr78X2ur/AgLCkmZgHffk/FerIX8S5zb/eII4bCcvJo0ANzeXhTShahdNbpnY6bpiszIAgIfiuKS9ziziWsamw==","cpu":["arm64"],"dev":true,"libc":["musl"],"license":"MIT","optional":true,"os":["linux"],"engines":{"node":"^20.19.0 || >=22.12.0"}},
  "node_modules/@rolldown/binding-linux-ppc64-gnu": {"version":"1.3.4","resolved":"https://registry.npmjs.org/@rolldown/binding-linux-ppc64-gnu/-/binding-linux-ppc64-gnu-1.3.4.tgz","integrity":"sha512-o9Wcn8nWrsQasaBRYM4d//FwhlBsTJYWkPVlhlt6FwzpwEoovY4IopRZjk5Fq3+ntRuSDORJjF/nA8sFeF2q6w==","cpu":["ppc64"],"dev":true,"libc":["glibc"],"license":"MIT","optional":true,"os":["linux"],"engines":{"node":"^20.19.0 || >=22.12.0"}},
  "node_modules/@rolldown/binding-linux-s390x-gnu": {"version":"1.3.4","resolved":"https://registry.npmjs.org/@rolldown/binding-linux-s390x-gnu/-/binding-linux-s390x-gnu-1.3.4.tgz","integrity":"sha512-UDWu4jkVcx2kiBKm3Ec//4lVCbeTWj8gmJ9SyLWCdLWtTlyq7fQVeVV/14nXvRtSLErvJ2+yA/Ux5taS31Y17Q==","cpu":["s390x"],"dev":true,"libc":["glibc"],"license":"MIT","optional":true,"os":["linux"],"engines":{"node":"^20.19.0 || >=22.12.0"}},
  "node_modules/@rolldown/binding-linux-x64-gnu": {"version":"1.3.4","resolved":"https://registry.npmjs.org/@rolldown/binding-linux-x64-gnu/-/binding-linux-x64-gnu-1.3.4.tgz","integrity":"sha512-W9mGtTa0w4fWh8RLMNPyaEhhcuqUfO07Q4I1bBc4PDMNg7gQSw0yPQNQ3D0qwbkXwxbyL4YrIzc8n6k1vuFExQ==","cpu":["x64"],"dev":true,"libc":["glibc"],"license":"MIT","optional":true,"os":["linux"],"engines":{"node":"^20.19.0 || >=22.12.0"}},
  "node_modules/@rolldown/binding-linux-x64-musl": {"version":"1.3.4","resolved":"https://registry.npmjs.org/@rolldown/binding-linux-x64-musl/-/binding-linux-x64-musl-1.3.4.tgz","integrity":"sha512-8B+ofyQZ7/aCmkqnyMonPr5zKLqMVNczhRGFNtdIuItiwNn8iQWJawMq2E58r7bxD1XEbtRRsULY/eCWwZQ01Q==","cpu":["x64"],"dev":true,"libc":["musl"],"license":"MIT","optional":true,"os":["linux"],"engines":{"node":"^20.19.0 || >=22.12.0"}},
  "node_modules/@rolldown/binding-openharmony-arm64": {"version":"1.3.4","resolved":"https://registry.npmjs.org/@rolldown/binding-openharmony-arm64/-/binding-openharmony-arm64-1.3.4.tgz","integrity":"sha512-TlD0FSZaC7o2B4NCe9V5N11ugTnhzTM9ksj4sgRLvrKosDzjEkvlsTX3ehkw4ZlPv8AADimZZTvJGEa16pfXug==","cpu":["arm64"],"dev":true,"license":"MIT","optional":true,"os":["openharmony"],"engines":{"node":"^20.19.0 || >=22.12.0"}},
  "node_modules/@rolldown/binding-wasm32-wasi": {"version":"1.3.4","resolved":"https://registry.npmjs.org/@rolldown/binding-wasm32-wasi/-/binding-wasm32-wasi-1.3.4.tgz","integrity":"sha512-jwO8P3o53ygo7b5061B7BeaJ1BGv3BKZ6jroFdw/01qWry7Z+qNBlDvulzbTle5s/A0Fc1FRgsTxrke9DvsSbA==","cpu":["wasm32"],"dev":true,"license":"MIT","optional":true,"dependencies":{"@oxc-project/types":"0.160.0"},"engines":{"node":"^20.19.0 || ^22.13.0 || >=23.5.0"}},
  "node_modules/@rolldown/binding-win32-arm64-msvc": {"version":"1.3.4","resolved":"https://registry.npmjs.org/@rolldown/binding-win32-arm64-msvc/-/binding-win32-arm64-msvc-1.3.4.tgz","integrity":"sha512-8adGMrNtrdzi2WD1ozhYapER59gD8Q/DV6SCKJlyG2HqULPdeQUBvMa33lTsiEYwIqTZUaIU2MmvPp5f1wbtXA==","cpu":["arm64"],"dev":true,"license":"MIT","optional":true,"os":["win32"],"engines":{"node":"^20.19.0 || >=22.12.0"}},
  "node_modules/@rolldown/binding-win32-x64-msvc": {"version":"1.3.4","resolved":"https://registry.npmjs.org/@rolldown/binding-win32-x64-msvc/-/binding-win32-x64-msvc-1.3.4.tgz","integrity":"sha512-rIMjtESdXJCIoOiUTroQ1Y1rjVDZkuUVRUxs3APX2vNv175D7TDWvzdELiIhzGq9cUNUFat+co+PTmPHPqSREg==","cpu":["x64"],"dev":true,"license":"MIT","optional":true,"os":["win32"],"engines":{"node":"^20.19.0 || >=22.12.0"}},
  "node_modules/@rolldown/pluginutils": {"version":"1.1.1","resolved":"https://registry.npmjs.org/@rolldown/pluginutils/-/pluginutils-1.1.1.tgz","integrity":"sha512-glFIJDvLNDtJhT9qrMFWLPbvS+skxgt4L0K8Ei2YtnhPysAJnsI7nyxSJxKj4ADeKX0OLjC4ntRkwpLOoS3rwA==","dev":true,"license":"MIT"},
  "node_modules/@types/react": {"version":"19.3.3","resolved":"https://registry.npmjs.org/@types/react/-/react-19.3.3.tgz","integrity":"sha512-K8uWpJc4teiuOPdiP1umjeA9rGMgVPiXuoL66fcS1QlwBT1WMqY8PORmub9FadopIs+RCW6siYEs7Lpq+vDlog==","dev":true,"license":"MIT","dependencies":{"csstype":"^3.2.2"}},
  "node_modules/@types/react-dom": {"version":"19.3.0","resolved":"https://registry.npmjs.org/@types/react-dom/-/react-dom-19.3.0.tgz","integrity":"sha512-ZI7bU42mZXXKHn/qNLEw2IrbiINU7X5+vfgdixBHkCNpYWXjKgfQ/P+uyGb5CjOLB9UcnTeg3rylQtV2hym44Q==","dev":true,"license":"MIT","peerDependencies":{"@types/react":"^19.3.0"}},
  "node_modules/@typescript/typescript-aix-ppc64": {"version":"7.0.2","resolved":"https://registry.npmjs.org/@typescript/typescript-aix-ppc64/-/typescript-aix-ppc64-7.0.2.tgz","integrity":"sha512-MTKKkWB7p/0E9xi1d1tHtZ5PiLkGEMIq88pK2CubZjOsLtYTLqhgIgi6zepFa+9GHZ6h05NMCkQxGKiPXMxXtQ==","cpu":["ppc64"],"dev":true,"license":"Apache-2.0","optional":true,"os":["aix"],"engines":{"node":">=16.20.0"}},
  "node_modules/@typescript/typescript-darwin-arm64": {"version":"7.0.2","resolved":"https://registry.npmjs.org/@typescript/typescript-darwin-arm64/-/typescript-darwin-arm64-7.0.2.tgz","integrity":"sha512-gowzar9MwS/aRWp6f3a4KUqzRjAZjOsmGNCM6LcTgXum+dBfgsBVMN+AgvOCCbguXyick6LJhpBszxMebJ8syA==","cpu":["arm64"],"dev":true,"license":"Apache-2.0","optional":true,"os":["darwin"],"engines":{"node":">=16.20.0"}},
  "node_modules/@typescript/typescript-darwin-x64": {"version":"7.0.2","resolved":"https://registry.npmjs.org/@typescript/typescript-darwin-x64/-/typescript-darwin-x64-7.0.2.tgz","integrity":"sha512-SZ9xZInqApNlNGc9s0W1VSsktYSOe9cFqNOIqmN1Gs8SmkjKZYFt017G4VwPxASInODuAdbTW7sXiFUf893RgA==","cpu":["x64"],"dev":true,"license":"Apache-2.0","optional":true,"os":["darwin"],"engines":{"node":">=16.20.0"}},
  "node_modules/@typescript/typescript-freebsd-arm64": {"version":"7.0.2","resolved":"https://registry.npmjs.org/@typescript/typescript-freebsd-arm64/-/typescript-freebsd-arm64-7.0.2.tgz","integrity":"sha512-W5NH4y/J0plIIS5b2xvTEkU7JFxyqdMAOgf+Ilhl0vHQXKO5dZoxd+C/jEtq56c4F3wk71RB4BMRQ2XdI+bwYQ==","cpu":["arm64"],"dev":true,"license":"Apache-2.0","optional":true,"os":["freebsd"],"engines":{"node":">=16.20.0"}},
  "node_modules/@typescript/typescript-freebsd-x64": {"version":"7.0.2","resolved":"https://registry.npmjs.org/@typescript/typescript-freebsd-x64/-/typescript-freebsd-x64-7.0.2.tgz","integrity":"sha512-UMGDx5sTpzNw3WiPebH7l90IWfJggEd+egHt/q6p7/Cm3zqoV7VxkGXt+3DxPIw8CcmvAB0j3sVVfbhX+M4Tpw==","cpu":["x64"],"dev":true,"license":"Apache-2.0","optional":true,"os":["freebsd"],"engines":{"node":">=16.20.0"}},
  "node_modules/@typescript/typescript-linux-arm": {"version":"7.0.2","resolved":"https://registry.npmjs.org/@typescript/typescript-linux-arm/-/typescript-linux-arm-7.0.2.tgz","integrity":"sha512-gffT3xPz9sR7j/YJExkyPntrI0P2EP9XbOyWzth2/Gs0RstK+90RBcO0ncXoXy/beYll1SXw846Nf2zdnEz0QQ==","cpu":["arm"],"dev":true,"license":"Apache-2.0","optional":true,"os":["linux"],"engines":{"node":">=16.20.0"}},
  "node_modules/@typescript/typescript-linux-arm64": {"version":"7.0.2","resolved":"https://registry.npmjs.org/@typescript/typescript-linux-arm64/-/typescript-linux-arm64-7.0.2.tgz","integrity":"sha512-Qh4eU4/y3yDjnfjjyPYihMj5/ODIlmt+Bzu17OI+fiSRDW57QmU5SiN63exPRNJPKUzcc1INa1NXdrJ+MqHjUQ==","cpu":["arm64"],"dev":true,"license":"Apache-2.0","optional":true,"os":["linux"],"engines":{"node":">=16.20.0"}},
  "node_modules/@typescript/typescript-linux-loong64": {"version":"7.0.2","resolved":"https://registry.npmjs.org/@typescript/typescript-linux-loong64/-/typescript-linux-loong64-7.0.2.tgz","integrity":"sha512-uEHck9i8hoAzXPiYRib1O7miOnz23SxIeVl6F4LXox+qov1K35jHcEW6VHKvZI+pyvl7fZEP4MCU5LYvIq1GuQ==","cpu":["loong64"],"dev":true,"license":"Apache-2.0","optional":true,"os":["linux"],"engines":{"node":">=16.20.0"}},
  "node_modules/@typescript/typescript-linux-mips64el": {"version":"7.0.2","resolved":"https://registry.npmjs.org/@typescript/typescript-linux-mips64el/-/typescript-linux-mips64el-7.0.2.tgz","integrity":"sha512-R4KvAMnE43W5Qeqb0Ly56O3mWMWIAgsMyz36DCaycd5nbg/9kzm0liw3JocfRqyJY0KPmzFjbswozXyW0DnIYA==","cpu":["mips64el"],"dev":true,"license":"Apache-2.0","optional":true,"os":["linux"],"engines":{"node":">=16.20.0"}},
  "node_modules/@typescript/typescript-linux-ppc64": {"version":"7.0.2","resolved":"https://registry.npmjs.org/@typescript/typescript-linux-ppc64/-/typescript-linux-ppc64-7.0.2.tgz","integrity":"sha512-DORx5b3sd/4S7eayxm4FQv+A7CrkUIGRaHiwI8oiHTAI1fAPWhF4J0vAlkC8biAlHSVVwxMQ3tjZ2/DVbnQiiA==","cpu":["ppc64"],"dev":true,"license":"Apache-2.0","optional":true,"os":["linux"],"engines":{"node":">=16.20.0"}},
  "node_modules/@typescript/typescript-linux-riscv64": {"version":"7.0.2","resolved":"https://registry.npmjs.org/@typescript/typescript-linux-riscv64/-/typescript-linux-riscv64-7.0.2.tgz","integrity":"sha512-wf0jqEDOjrPRnKwYRyyJDRo11KMbvMFrU+q4zqKyChODBzvlkbhNQfKvLxQCcwTpdDaXSHZTVuh0JoCrKCUMHQ==","cpu":["riscv64"],"dev":true,"license":"Apache-2.0","optional":true,"os":["linux"],"engines":{"node":">=16.20.0"}},
  "node_modules/@typescript/typescript-linux-s390x": {"version":"7.0.2","resolved":"https://registry.npmjs.org/@typescript/typescript-linux-s390x/-/typescript-linux-s390x-7.0.2.tgz","integrity":"sha512-IkwJc3L7yhytWd/ewjyxNDfOmswCm9GWMJT/ue/dU4aZNbwZeYAetq42VyLmsmSjvoX7z74X6ZaYCtzAr0EuGw==","cpu":["s390x"],"dev":true,"license":"Apache-2.0","optional":true,"os":["linux"],"engines":{"node":">=16.20.0"}},
  "node_modules/@typescript/typescript-linux-x64": {"version":"7.0.2","resolved":"https://registry.npmjs.org/@typescript/typescript-linux-x64/-/typescript-linux-x64-7.0.2.tgz","integrity":"sha512-EYdf2cNg7rgCWJnxCdJ+F3V39O8ihb37eHAu1LK8oAFizgTQbPOK7zHHXbPt8rX24COqODXeI3sIf0fCXG7H/A==","cpu":["x64"],"dev":true,"license":"Apache-2.0","optional":true,"os":["linux"],"engines":{"node":">=16.20.0"}},
  "node_modules/@typescript/typescript-netbsd-arm64": {"version":"7.0.2","resolved":"https://registry.npmjs.org/@typescript/typescript-netbsd-arm64/-/typescript-netbsd-arm64-7.0.2.tgz","integrity":"sha512-+polYF4MF04aPpO5FTkHran9yUQDSXqy5GiSDKpsll5jy3l3+g9QLhpf39T+ePtefhXLOGrLl0QIjkQP6VnelA==","cpu":["arm64"],"dev":true,"license":"Apache-2.0","optional":true,"os":["netbsd"],"engines":{"node":">=16.20.0"}},
  "node_modules/@typescript/typescript-netbsd-x64": {"version":"7.0.2","resolved":"https://registry.npmjs.org/@typescript/typescript-netbsd-x64/-/typescript-netbsd-x64-7.0.2.tgz","integrity":"sha512-8YIT0EHM/3dq10ZOVF/A7pc/YSMtbcecct4rWtexrnSCHOPcpC2KTLXfTCR6vDpnSiY12heNb1GiN/wu+T/FyA==","cpu":["x64"],"dev":true,"license":"Apache-2.0","optional":true,"os":["netbsd"],"engines":{"node":">=16.20.0"}},
  "node_modules/@typescript/typescript-openbsd-arm64": {"version":"7.0.2","resolved":"https://registry.npmjs.org/@typescript/typescript-openbsd-arm64/-/typescript-openbsd-arm64-7.0.2.tgz","integrity":"sha512-APT8+ClYnuYm1u9+kgGXoMj2VzWzcymwh2gNSQVySHfkRDGOTVkoWLjCmOQSaO+PoqQ57B0flRp9SA+7GnnkzQ==","cpu":["arm64"],"dev":true,"license":"Apache-2.0","optional":true,"os":["openbsd"],"engines":{"node":">=16.20.0"}},
  "node_modules/@typescript/typescript-openbsd-x64": {"version":"7.0.2","resolved":"https://registry.npmjs.org/@typescript/typescript-openbsd-x64/-/typescript-openbsd-x64-7.0.2.tgz","integrity":"sha512-yX7s+Q0Dln0Dt9tEzZsAjXXR/+ytBM7AlglaqyeMPxQszJ1JhlJdZ6jLA+IzldHtflX81em7lDao1xXu+aRRkg==","cpu":["x64"],"dev":true,"license":"Apache-2.0","optional":true,"os":["openbsd"],"engines":{"node":">=16.20.0"}},
  "node_modules/@typescript/typescript-sunos-x64": {"version":"7.0.2","resolved":"https://registry.npmjs.org/@typescript/typescript-sunos-x64/-/typescript-sunos-x64-7.0.2.tgz","integrity":"sha512-dLJDGaLZ1D4HPQn62u1n8mBDkJREwMsAkCdkwd4Ieqw+x3TUyTsqY0YiBCtE6H6OzzgGk3iuZ3vFWRS+E8/d1g==","cpu":["x64"],"dev":true,"license":"Apache-2.0","optional":true,"os":["sunos"],"engines":{"node":">=16.20.0"}},
  "node_modules/@typescript/typescript-win32-arm64": {"version":"7.0.2","resolved":"https://registry.npmjs.org/@typescript/typescript-win32-arm64/-/typescript-win32-arm64-7.0.2.tgz","integrity":"sha512-Gyl1Vy6OsWesLzmq+EP0Fb7b4Nid5232AvcA2SFcdYreldpNtYFFofPjnt62y9hQy7VTaZp65ICJjuAQRaVcIQ==","cpu":["arm64"],"dev":true,"license":"Apache-2.0","optional":true,"os":["win32"],"engines":{"node":">=16.20.0"}},
  "node_modules/@typescript/typescript-win32-x64": {"version":"7.0.2","resolved":"https://registry.npmjs.org/@typescript/typescript-win32-x64/-/typescript-win32-x64-7.0.2.tgz","integrity":"sha512-0BQ3HkAHHlKLSp1qRvf3SUhGpGsDuhB/jgFw75guyqbxJqEaS0Cw/VFO8i2nHglJUzQCRtMMR/IBAKE3ETMC4g==","cpu":["x64"],"dev":true,"license":"Apache-2.0","optional":true,"os":["win32"],"engines":{"node":">=16.20.0"}},
  "node_modules/@vitejs/plugin-react": {"version":"6.3.1","resolved":"https://registry.npmjs.org/@vitejs/plugin-react/-/plugin-react-6.3.1.tgz","integrity":"sha512-kYc/mQZ8hnpFXNJXdrbm6kUbLya+V+Q5o3V2j06tR+4lVSyY9Pgx0eBw+eYTVseNUiMY2hr/3PM/EHVOYNKuHw==","dev":true,"license":"MIT","dependencies":{"@rolldown/pluginutils":"^1.1.1"},"engines":{"node":"^20.19.0 || >=22.12.0"},"peerDependencies":{"@rolldown/plugin-babel":"^0.1.7 || ^0.2.0 || ^0.3.0","babel-plugin-react-compiler":"^1.0.0","oxc-transform-react":">=0.152.0 <0.157.0","vite":"^8.0.0"},"peerDependenciesMeta":{"@rolldown/plugin-babel":{"optional":true},"babel-plugin-react-compiler":{"optional":true},"oxc-transform-react":{"optional":true}}},
  "node_modules/csstype": {"version":"3.2.4","resolved":"https://registry.npmjs.org/csstype/-/csstype-3.2.4.tgz","integrity":"sha512-PoKaoPzQapnEoqUSnHx1u6W6ku8CVEgKsnpmmzU3m1nwkidpPBQ8V/Zq2+bWNrsOKoKLwTGdbx6xF7BXP1zLVQ==","dev":true,"license":"MIT"},
  "node_modules/detect-libc": {"version":"2.1.2","resolved":"https://registry.npmjs.org/detect-libc/-/detect-libc-2.1.2.tgz","integrity":"sha512-Btj2BOOO83o3WyH59e8MgXsxEQVcarkUOpEYrubB0urwnN10yQ364rsiByU11nZlqWYZm05i/of7io4mzihBtQ==","dev":true,"license":"Apache-2.0","engines":{"node":">=8"}},
  "node_modules/fdir": {"version":"6.5.0","resolved":"https://registry.npmjs.org/fdir/-/fdir-6.5.0.tgz","integrity":"sha512-tIbYtZbucOs0BRGqPJkshJUYdL+SDH7dVM8gjy+ERp3WAUjLEFJE+02kanyHtwjWOnwrKYBiwAmM0p4kLJAnXg==","dev":true,"license":"MIT","engines":{"node":">=12.0.0"},"peerDependencies":{"picomatch":"^3 || ^4"},"peerDependenciesMeta":{"picomatch":{"optional":true}}},
  "node_modules/fsevents": {"version":"2.3.3","resolved":"https://registry.npmjs.org/fsevents/-/fsevents-2.3.3.tgz","integrity":"sha512-5xoDfX+fL7faATnagmWPpbFtwh/R77WmMMqqHGS65C3vvB0YHrgF+B1YmZ3441tMj5n63k0212XNoJwzlhffQw==","dev":true,"hasInstallScript":true,"license":"MIT","optional":true,"os":["darwin"],"engines":{"node":"^8.16.0 || ^10.6.0 || >=11.0.0"}},
  "node_modules/lightningcss": {"version":"1.33.0","resolved":"https://registry.npmjs.org/lightningcss/-/lightningcss-1.33.0.tgz","integrity":"sha512-WkUDrojuJs0xkgGf2udWxa3yGBRxPtxUkB79i6aCZLRgc7PM8fZe9TosfPDcvEpQZbuFASnHYmRLBLUbmLOIIA==","dev":true,"license":"MPL-2.0","dependencies":{"detect-libc":"^2.0.3"},"engines":{"node":">= 12.0.0"},"funding":{"type":"opencollective","url":"https://opencollective.com/parcel"},"optionalDependencies":{"lightningcss-android-arm64":"1.33.0","lightningcss-darwin-arm64":"1.33.0","lightningcss-darwin-x64":"1.33.0","lightningcss-freebsd-x64":"1.33.0","lightningcss-linux-arm-gnueabihf":"1.33.0","lightningcss-linux-arm64-gnu":"1.33.0","lightningcss-linux-arm64-musl":"1.33.0","lightningcss-linux-x64-gnu":"1.33.0","lightningcss-linux-x64-musl":"1.33.0","lightningcss-win32-arm64-msvc":"1.33.0","lightningcss-win32-x64-msvc":"1.33.0"}},
  "node_modules/lightningcss-android-arm64": {"version":"1.33.0","resolved":"https://registry.npmjs.org/lightningcss-android-arm64/-/lightningcss-android-arm64-1.33.0.tgz","integrity":"sha512-gEpRTalKdosp4Bb8qWtc2iOgE5SeIHlpS1up9bFq2wAyYhl1UdTObYiHe98zEM9SQvSoqQZ1IQD0JNpg3Ml5pg==","cpu":["arm64"],"dev":true,"license":"MPL-2.0","optional":true,"os":["android"],"engines":{"node":">= 12.0.0"},"funding":{"type":"opencollective","url":"https://opencollective.com/parcel"}},
  "node_modules/lightningcss-darwin-arm64": {"version":"1.33.0","resolved":"https://registry.npmjs.org/lightningcss-darwin-arm64/-/lightningcss-darwin-arm64-1.33.0.tgz","integrity":"sha512-Sciaz8eenNTKn9b3t7+xr0ipTp9YxKQY4npwQ3mrRuL0BAVHBLyZxofhaKBAVtzmtRZ/zTyo0/to4B1uWG/Djg==","cpu":["arm64"],"dev":true,"license":"MPL-2.0","optional":true,"os":["darwin"],"engines":{"node":">= 12.0.0"},"funding":{"type":"opencollective","url":"https://opencollective.com/parcel"}},
  "node_modules/lightningcss-darwin-x64": {"version":"1.33.0","resolved":"https://registry.npmjs.org/lightningcss-darwin-x64/-/lightningcss-darwin-x64-1.33.0.tgz","integrity":"sha512-Z5UPAxzrjlWNNyGy6i65cJzzvgJ5D3T6wMvs+gWpY9d7qRhANrxqAp6LhxIgZhWEw18RfJTGcRxjuLIBr+m8XQ==","cpu":["x64"],"dev":true,"license":"MPL-2.0","optional":true,"os":["darwin"],"engines":{"node":">= 12.0.0"},"funding":{"type":"opencollective","url":"https://opencollective.com/parcel"}},
  "node_modules/lightningcss-freebsd-x64": {"version":"1.33.0","resolved":"https://registry.npmjs.org/lightningcss-freebsd-x64/-/lightningcss-freebsd-x64-1.33.0.tgz","integrity":"sha512-QQM/Ti/hQajJwCY+RiWuCZ9sdtI/XQk7nDK5vC8kkdwixezOlDgvDx7+RT+QjK6FcFT4MpsuoBnHIo/O3StRRg==","cpu":["x64"],"dev":true,"license":"MPL-2.0","optional":true,"os":["freebsd"],"engines":{"node":">= 12.0.0"},"funding":{"type":"opencollective","url":"https://opencollective.com/parcel"}},
  "node_modules/lightningcss-linux-arm-gnueabihf": {"version":"1.33.0","resolved":"https://registry.npmjs.org/lightningcss-linux-arm-gnueabihf/-/lightningcss-linux-arm-gnueabihf-1.33.0.tgz","integrity":"sha512-N7FVBe6iS24MlM6R/4RBTxGhQheZGs7tiQ9U32UtF75NzP5Q7xWPRqLBCKxlRQRk3rY1jCIPLzx7WzOhuUIRLQ==","cpu":["arm"],"dev":true,"license":"MPL-2.0","optional":true,"os":["linux"],"engines":{"node":">= 12.0.0"},"funding":{"type":"opencollective","url":"https://opencollective.com/parcel"}},
  "node_modules/lightningcss-linux-arm64-gnu": {"version":"1.33.0","resolved":"https://registry.npmjs.org/lightningcss-linux-arm64-gnu/-/lightningcss-linux-arm64-gnu-1.33.0.tgz","integrity":"sha512-j2v/itmy4HlNxlc6voKXYgBqNi0Ng2LShg4z7GufpEgs05P+2suBVyi9I6YHq5uoVFx9ETin3eCEhLVyXGQnKg==","cpu":["arm64"],"dev":true,"libc":["glibc"],"license":"MPL-2.0","optional":true,"os":["linux"],"engines":{"node":">= 12.0.0"},"funding":{"type":"opencollective","url":"https://opencollective.com/parcel"}},
  "node_modules/lightningcss-linux-arm64-musl": {"version":"1.33.0","resolved":"https://registry.npmjs.org/lightningcss-linux-arm64-musl/-/lightningcss-linux-arm64-musl-1.33.0.tgz","integrity":"sha512-yiO5ROMuYQgXbC60yjZU5CYSFZGKXL0HFATXt9mHJn1+zW55oCtMI9NfcVhYLMFDL7gV7oBPon/EmMMGg2OvtQ==","cpu":["arm64"],"dev":true,"libc":["musl"],"license":"MPL-2.0","optional":true,"os":["linux"],"engines":{"node":">= 12.0.0"},"funding":{"type":"opencollective","url":"https://opencollective.com/parcel"}},
  "node_modules/lightningcss-linux-x64-gnu": {"version":"1.33.0","resolved":"https://registry.npmjs.org/lightningcss-linux-x64-gnu/-/lightningcss-linux-x64-gnu-1.33.0.tgz","integrity":"sha512-ar+Ju7LmcN0Jo4FpL4hpFybwNG9/3A/Br5KW2n2jyODg3MEZXaDYADdemoNS+BDNfMgKvylJLj4S5tyRActuAg==","cpu":["x64"],"dev":true,"libc":["glibc"],"license":"MPL-2.0","optional":true,"os":["linux"],"engines":{"node":">= 12.0.0"},"funding":{"type":"opencollective","url":"https://opencollective.com/parcel"}},
  "node_modules/lightningcss-linux-x64-musl": {"version":"1.33.0","resolved":"https://registry.npmjs.org/lightningcss-linux-x64-musl/-/lightningcss-linux-x64-musl-1.33.0.tgz","integrity":"sha512-RYiYbkokw0trfKqqzfF55lginwEPrD3OJDfTuJzFs1MK6iFnDenaz1fqLLtX4ITG3OktJQXOeTaw1awrBAlZPw==","cpu":["x64"],"dev":true,"libc":["musl"],"license":"MPL-2.0","optional":true,"os":["linux"],"engines":{"node":">= 12.0.0"},"funding":{"type":"opencollective","url":"https://opencollective.com/parcel"}},
  "node_modules/lightningcss-win32-arm64-msvc": {"version":"1.33.0","resolved":"https://registry.npmjs.org/lightningcss-win32-arm64-msvc/-/lightningcss-win32-arm64-msvc-1.33.0.tgz","integrity":"sha512-1K+MPfLSFVpphzpdbfkhlWk6wBrTObBzS2T6db10PNOZgR9GoVsAWzwNyuhUYYbTp23j+4RrncfujZ4uAzXvwA==","cpu":["arm64"],"dev":true,"license":"MPL-2.0","optional":true,"os":["win32"],"engines":{"node":">= 12.0.0"},"funding":{"type":"opencollective","url":"https://opencollective.com/parcel"}},
  "node_modules/lightningcss-win32-x64-msvc": {"version":"1.33.0","resolved":"https://registry.npmjs.org/lightningcss-win32-x64-msvc/-/lightningcss-win32-x64-msvc-1.33.0.tgz","integrity":"sha512-OlEICDx/Xl0FqSp4bry8zFnCvGpig3Gl4gCquvYwHuqJKEC1+n9NgDniFvqHGmMv1ZkqDJrDqKKSykTDX+ehuA==","cpu":["x64"],"dev":true,"license":"MPL-2.0","optional":true,"os":["win32"],"engines":{"node":">= 12.0.0"},"funding":{"type":"opencollective","url":"https://opencollective.com/parcel"}},
  "node_modules/nanoid": {"version":"3.3.20","resolved":"https://registry.npmjs.org/nanoid/-/nanoid-3.3.20.tgz","integrity":"sha512-uKdg2G3GNCKQn9byYOpxbGqrT2fGO5KRt5J/8b3pok8rT6qxGWF6hxMyJiEYtAf+FVyYuD9hRaDqX5uPFYJ4ZQ==","dev":true,"funding":[{"type":"github","url":"https://github.com/sponsors/ai"}],"license":"MIT","bin":{"nanoid":"bin/nanoid.cjs"},"engines":{"node":"^10 || ^12 || ^13.7 || ^14 || >=15.0.1"}},
  "node_modules/napi-windows-process-start-time": {"version":"0.1.0","resolved":"https://registry.npmjs.org/napi-windows-process-start-time/-/napi-windows-process-start-time-0.1.0.tgz","integrity":"sha512-zHxhzKsIFu3elch3eFw69WEUGc79DFhbc3nD/WEOzWL/pFFLZRW13EHnuO0c+0YjncE5uCaS9ICHxOBXkb6vPw==","cpu":["x64","arm64"],"dev":true,"license":"MIT","optional":true,"os":["win32"],"engines":{"node":">=20"}},
  "node_modules/picocolors": {"version":"1.1.1","resolved":"https://registry.npmjs.org/picocolors/-/picocolors-1.1.1.tgz","integrity":"sha512-xceH2snhtb5M9liqDsmEw56le376mTZkEX/jEb/RxNFyegNul7eNslCXP9FDj/Lcu0X8KEyMceP2ntpaHrDEVA==","dev":true,"license":"ISC"},
  "node_modules/picomatch": {"version":"4.0.7","resolved":"https://registry.npmjs.org/picomatch/-/picomatch-4.0.7.tgz","integrity":"sha512-qcJu88Q2IWqJsDD529JKMdwGm/dvInW4HvQnRwiH9JtihJvzGOscDtHE3x1pBKeUOTysQ8kVmLnJ2kJu7yhcGA==","dev":true,"license":"MIT","engines":{"node":">=12"},"funding":{"url":"https://github.com/sponsors/jonschlinkert"}},
  "node_modules/postcss": {"version":"8.5.34","resolved":"https://registry.npmjs.org/postcss/-/postcss-8.5.34.tgz","integrity":"sha512-P1Qzj0XXZjMda74C7qiVnBG90UKNbyNUAOeQRBW8X63RsIMV57gevRqjnkELdwtZ/S2/uQFksJhmwuN8xShLPw==","dev":true,"funding":[{"type":"opencollective","url":"https://opencollective.com/postcss/"},{"type":"tidelift","url":"https://tidelift.com/funding/github/npm/postcss"},{"type":"github","url":"https://github.com/sponsors/ai"}],"license":"MIT","dependencies":{"nanoid":"^3.3.20","picocolors":"^1.1.1","source-map-js":"^1.2.4"},"engines":{"node":"^10 || ^12 || >=14"}},
  "node_modules/react": {"version":"19.3.1","resolved":"https://registry.npmjs.org/react/-/react-19.3.1.tgz","integrity":"sha512-QNhWdt7nrgVWWQG58QuGsAR3jv3Hbe4mb4vz7w2csnHavciZJgda1CPNaldF6eVxv90ud3jUXpKlHL69gO38yw==","license":"MIT","engines":{"node":">=0.10.0"}},
  "node_modules/react-dom": {"version":"19.3.1","resolved":"https://registry.npmjs.org/react-dom/-/react-dom-19.3.1.tgz","integrity":"sha512-Y0bARz53lhEC1NMCASs0/j+faB/zqt3R8hpvg1e8+61ZVJ4UL0UdC4cBbXfZMcIuhrfgeILTLe+ZeBCavQPtKQ==","license":"MIT","dependencies":{"scheduler":"^0.28.0"},"peerDependencies":{"react":"^19.3.1"}},
  "node_modules/rolldown": {"version":"1.3.4","resolved":"https://registry.npmjs.org/rolldown/-/rolldown-1.3.4.tgz","integrity":"sha512-p2rq4bfBmF0M6yaR8+A89fbkBQynZI2fxUW4G07eq9kpctAkpo7q5BZ4X4Mo4XZ7HHROu33cX9PeopUFN6u+2Q==","dev":true,"license":"MIT","dependencies":{"@oxc-project/types":"=0.160.0","@rolldown/pluginutils":"^1.0.0"},"bin":{"rolldown":"bin/cli.mjs"},"engines":{"node":"^20.19.0 || >=22.12.0"},"optionalDependencies":{"@rolldown/binding-android-arm-eabi":"1.3.4","@rolldown/binding-android-arm64":"1.3.4","@rolldown/binding-darwin-arm64":"1.3.4","@rolldown/binding-darwin-x64":"1.3.4","@rolldown/binding-freebsd-x64":"1.3.4","@rolldown/binding-linux-arm-gnueabihf":"1.3.4","@rolldown/binding-linux-arm64-gnu":"1.3.4","@rolldown/binding-linux-arm64-musl":"1.3.4","@rolldown/binding-linux-ppc64-gnu":"1.3.4","@rolldown/binding-linux-s390x-gnu":"1.3.4","@rolldown/binding-linux-x64-gnu":"1.3.4","@rolldown/binding-linux-x64-musl":"1.3.4","@rolldown/binding-openharmony-arm64":"1.3.4","@rolldown/binding-wasm32-wasi":"1.3.4","@rolldown/binding-win32-arm64-msvc":"1.3.4","@rolldown/binding-win32-x64-msvc":"1.3.4"}},
  "node_modules/scheduler": {"version":"0.28.0","resolved":"https://registry.npmjs.org/scheduler/-/scheduler-0.28.0.tgz","integrity":"sha512-juorfCmIkIw8tT+p5BXSm6PJjQF/ycEYmKyzURCIt/RaZIhL+PulbQ9Yu2z1HdOJDdqDTlxA1+xKBmHXJsczAw==","license":"MIT"},
  "node_modules/source-map-js": {"version":"1.3.0","resolved":"https://registry.npmjs.org/source-map-js/-/source-map-js-1.3.0.tgz","integrity":"sha512-pdUVfIWcK0kCgK831ibqkZDcL7I9zljjOu0TQFnA+fiQ6y1CYqYB7RkTOHHO45FGMg5P/Mvk/+4ToQ7gAYAL5Q==","dev":true,"license":"BSD-3-Clause","engines":{"node":">=6.0.0"}},
  "node_modules/tinyglobby": {"version":"0.2.17","resolved":"https://registry.npmjs.org/tinyglobby/-/tinyglobby-0.2.17.tgz","integrity":"sha512-wXR/dYpcqKmfWpEdZjiKJOwCNFndD0DMnrW/cYjVGttEkBfVgcLFHoNrlj47mjOVic9yyNu65alsgF4NQyTa2g==","dev":true,"license":"MIT","dependencies":{"fdir":"^6.5.0","picomatch":"^4.0.4"},"engines":{"node":">=12.0.0"},"funding":{"url":"https://github.com/sponsors/SuperchupuDev"}},
  "node_modules/typescript": {"version":"7.0.2","resolved":"https://registry.npmjs.org/typescript/-/typescript-7.0.2.tgz","integrity":"sha512-8FYau96o3NKOhbjKi/qNvG/W5jhzxkbdm5sj9AbZ/5T5sWqn3hJgLfGx27sRKZWTvyzCP8dLRBTf5tBTSRVUNA==","dev":true,"license":"Apache-2.0","bin":{"tsc":"bin/tsc"},"engines":{"node":">=16.20.0"},"optionalDependencies":{"@typescript/typescript-aix-ppc64":"7.0.2","@typescript/typescript-darwin-arm64":"7.0.2","@typescript/typescript-darwin-x64":"7.0.2","@typescript/typescript-freebsd-arm64":"7.0.2","@typescript/typescript-freebsd-x64":"7.0.2","@typescript/typescript-linux-arm":"7.0.2","@typescript/typescript-linux-arm64":"7.0.2","@typescript/typescript-linux-loong64":"7.0.2","@typescript/typescript-linux-mips64el":"7.0.2","@typescript/typescript-linux-ppc64":"7.0.2","@typescript/typescript-linux-riscv64":"7.0.2","@typescript/typescript-linux-s390x":"7.0.2","@typescript/typescript-linux-x64":"7.0.2","@typescript/typescript-netbsd-arm64":"7.0.2","@typescript/typescript-netbsd-x64":"7.0.2","@typescript/typescript-openbsd-arm64":"7.0.2","@typescript/typescript-openbsd-x64":"7.0.2","@typescript/typescript-sunos-x64":"7.0.2","@typescript/typescript-win32-arm64":"7.0.2","@typescript/typescript-win32-x64":"7.0.2"}},
  "node_modules/vite": {"version":"8.4.1","resolved":"https://registry.npmjs.org/vite/-/vite-8.4.1.tgz","integrity":"sha512-2bl8n3+GkKBKQQR8CZC+t+3NvjWCBNh9S0Dbfu7hr7+Jjeg71jcZk7uKF6mo8GZXjIws+Nl6jhvAfHUO320VuQ==","dev":true,"license":"MIT","dependencies":{"lightningcss":"^1.33.0","picomatch":"^4.0.7","postcss":"^8.5.34","rolldown":"~1.3.4","tinyglobby":"^0.2.17"},"bin":{"vite":"bin/vite.js"},"engines":{"node":"^20.19.0 || >=22.12.0"},"funding":{"url":"https://github.com/vitejs/vite?sponsor=1"},"optionalDependencies":{"fsevents":"~2.3.3","napi-windows-process-start-time":"^0.1.0"},"peerDependencies":{"@types/node":"^20.19.0 || >=22.12.0","@vitejs/devtools":"^0.7.1 || ^0.8.0","esbuild":"^0.27.0 || ^0.28.0","jiti":">=1.21.0","less":"^4.0.0","sass":"^1.70.0","sass-embedded":"^1.70.0","stylus":">=0.54.8","sugarss":"^5.0.0","terser":"^5.16.0","tsx":"^4.8.1","yaml":"^2.4.2"},"peerDependenciesMeta":{"@types/node":{"optional":true},"@vitejs/devtools":{"optional":true},"esbuild":{"optional":true},"jiti":{"optional":true},"less":{"optional":true},"sass":{"optional":true},"sass-embedded":{"optional":true},"stylus":{"optional":true},"sugarss":{"optional":true},"terser":{"optional":true},"tsx":{"optional":true},"yaml":{"optional":true}}}
  }
  """

  @lock_packages Jason.decode!(@lock_packages_json)

  @doc """
  Create a new entry's scaffold.

  ## Parameters

  - `ctx` - Sanctum context
  - `name` - The entry's name (lowercase alphanumeric + hyphens)
  - `kind` - The entry's kind: `"r"` a reagent, `"t"` a tincture
  - `version` - Semver version string (e.g. "0.1.0")
  - `opts` - `template:` names a tincture's template
    (`Compendium.tincture_templates/0`); the vanilla one when absent

  ## Returns

  - `{:ok, result}` with status, reference, and list of created files
  - `{:error, {:conflict, sentence}}` when files already stand at the
    version's path
  - `{:error, sentence}` on any other refusal or a write error
  """
  @spec create(Context.t(), String.t(), String.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, String.t() | {:conflict, String.t()}}
  def create(%Context{} = ctx, name, kind, version, opts \\ []) do
    with :ok <- validate_name(name),
         :ok <- validate_kind(kind),
         :ok <- validate_version(version),
         {:ok, template} <- validate_template(kind, Keyword.get(opts, :template)),
         :ok <- check_not_exists(ctx, name, kind, version) do
      base_path = base_path(name, kind, version)

      files =
        case {kind, template} do
          {"t", %{name: "react"} = template} ->
            react_tincture_files(base_path, name, version, template)

          {"t", %{name: "vite"} = template} ->
            vite_tincture_files(base_path, name, version, template)

          {"t", template} ->
            [
              {base_path ++ [Compendium.EntryPath.manifest_name()],
               tincture_manifest_for(name, version, template)},
              {base_path ++ ["index.html"], tincture_index_html(name)},
              {base_path ++ ["app.js"], tincture_app_js()},
              {base_path ++ ["style.css"], tincture_style_css()}
            ] ++
              own_files(base_path, name, "vanilla") ++
              [
                {base_path ++ Compendium.Tincture.default_icon(), placeholder_icon_svg()},
                {base_path ++ Compendium.Tincture.default_preview(), placeholder_preview_svg()}
              ]

          {"r", nil} ->
            [
              {base_path ++ [Compendium.EntryPath.manifest_name()],
               reagent_manifest(name, version)},
              {base_path ++ ["src", "Cargo.toml"], Prima.CargoToml.template()},
              {base_path ++ ["src", "wit", "world.wit"], reagent_world()},
              {base_path ++ ["src", "src", "lib.rs"], reagent_lib_rs()}
            ] ++ host_wit_files(base_path)
        end

      rel_files =
        Enum.map(files, fn {path, content} -> {Enum.drop(path, length(base_path)), content} end)

      # Scaffolds are exempt from Sanctum.Tenancy.Caps.
      case Arca.Overlay.commit_unit(Sanctum.Context.actor(ctx), base_path, {:files, rel_files},
             cap: :exempt
           ) do
        {:ok, written} ->
          reference = local_ref(kind, name, version)
          # In write order — the manifest (the unit's completion sentinel)
          # is last, and the list is the witness.
          file_list = Enum.map(written, &Path.join(base_path ++ &1))

          {:ok,
           %{
             status: "created",
             reference: reference,
             files: file_list,
             next_steps: [
               where_to_edit(base_path) | next_steps(kind, reference, template && template.name)
             ]
           }}

        # A commit's typed refusals are the vocabulary the surfaces
        # render — another writer holding the unit is not a broken store
        # — so they are answered as themselves; anything else is a
        # storage term, said in words.
        {:error, reason} = refusal ->
          if Prima.Refusal.reason?(reason),
            do: refusal,
            else: {:error, "Failed to write scaffold files: #{Refusals.render(reason)}"}
      end
    end
  end

  # ============================================================================
  # Validation
  # ============================================================================

  defp validate_name(name) when is_binary(name) do
    # The entry name grammar lives in one place; a scaffold that accepted a
    # name registration refuses would strand the user one step later.
    case Prima.EntryRef.validate_name(name) do
      :ok -> :ok
      {:error, reason} -> {:error, "Invalid entry name: '#{name}'. #{reason}"}
    end
  end

  defp validate_name(_), do: {:error, "Missing required argument: name"}

  defp validate_kind(nil), do: {:error, "Missing required argument: kind"}
  defp validate_kind(kind), do: Prima.EntryRef.validate_kind(kind)

  # Use the shared entry version grammar.
  defp validate_version(version) when is_binary(version) do
    case Prima.EntryRef.validate_version(version) do
      :ok -> :ok
      {:error, _} -> {:error, "Invalid version: '#{version}'. Must be valid semver (e.g. 0.1.0)"}
    end
  end

  defp validate_version(_), do: {:error, "Missing required argument: version"}

  # A tincture starts from one of the frame's templates
  # (`Compendium.tincture_templates/0`), vanilla when none is named; a
  # reagent starts from the one reagent template and names none.
  @default_template "vanilla"

  defp validate_template("t", name) do
    templates = Compendium.tincture_templates()

    case Enum.find(templates, &(&1.name == (name || @default_template))) do
      nil ->
        {:error,
         "Unknown template: '#{name}'. A tincture starts from one of: " <>
           Enum.map_join(templates, ", ", & &1.name)}

      template ->
        {:ok, template}
    end
  end

  defp validate_template("r", _name), do: {:ok, nil}

  # A version the server ships is never scaffolded over, held by the
  # athanor or not: the seed is the default for that name and version. A
  # seed-catalog outage refuses loudly rather than falling through to the
  # generic "already exists" and sending someone deleting what a release
  # ships.
  defp check_not_exists(ctx, name, kind, version) do
    path = base_path(name, kind, version) ++ [Compendium.EntryPath.manifest_name()]

    case Compendium.Provenance.shipped_versions(ctx.instance, kind, name) do
      {:ok, shipped} ->
        cond do
          version in shipped ->
            {:error,
             "#{local_ref(kind, name, version)} is bundled with the server — edit your copy " <>
               "in place, or scaffold a new version or name"}

          Arca.exists?(Sanctum.Context.actor(ctx), path) ->
            # Files stand here whether or not a build of them ever did, so
            # the sentence claims no entry that works.
            {:error,
             {:conflict,
              "There are already files for #{local_ref(kind, name, version)}, so nothing was " <>
                "made. Files are not a build: inspect the entry to see whether it is built."}}

          true ->
            :ok
        end

      {:error, reason} ->
        {:error, "Cannot scaffold right now — seed media unreadable: #{Refusals.render(reason)}"}
    end
  end

  # ============================================================================
  # Path Helpers
  # ============================================================================

  # The one spelling of a local reference — never hand-interpolated.
  defp local_ref(kind, name, version),
    do: Prima.EntryRef.build(kind, Compendium.EntryPath.default_publisher(), name, version)

  defp base_path(name, kind, version) do
    Compendium.EntryPath.version_dir(
      kind,
      Compendium.EntryPath.default_publisher(),
      name,
      version
    )
  end

  # ============================================================================
  # Templates
  # ============================================================================

  # A reagent that asks for nothing: what it reaches is declared in its
  # needs and caps blocks, written later like any other file of the entry.
  defp reagent_manifest(name, version) do
    safe_encode_pretty(%{
      name: name,
      version: version,
      publisher: Compendium.EntryPath.default_publisher(),
      description: "TODO: Describe your reagent",
      dependencies: %{
        static: []
      }
    })
  end

  # The template names the entry and, for a built tincture, the build tool.
  defp tincture_manifest_for(name, version, template) do
    tincture =
      %{entry: template.entry, icon: "palette"}
      |> then(&if template.build, do: Map.put(&1, :build, %{tool: template.build}), else: &1)

    safe_encode_pretty(%{
      name: name,
      version: version,
      publisher: Compendium.EntryPath.default_publisher(),
      description: "A tincture made in CYFR.",
      tincture: tincture,
      dependencies: %{
        static: []
      }
    })
  end

  defp safe_encode_pretty(data) do
    case Jason.encode(data, pretty: true) do
      {:ok, json} -> json
      {:error, _} -> "{}"
    end
  end

  # The reagent's own world: CYFR's included, whose functions become its
  # imports as it uses them, and one plain-named interface it exports, so
  # each function is called as `api#<function>`.
  defp reagent_world do
    """
    package local:reagent;

    world reagent {
        include #{Prima.WIT.world()};

        /// What this reagent does. Each function's doc comment is the
        /// description its callers read, and its types are the arguments a
        /// JSON caller sends.
        export api: interface {
            /// Greet `name`.
            greet: func(name: string) -> string;
        }
    }
    """
  end

  defp reagent_lib_rs do
    """
    wit_bindgen::generate!({ path: "wit", world: "reagent", generate_all });

    use exports::api::Guest;

    struct Reagent;

    impl Guest for Reagent {
        fn greet(name: String) -> String {
            // TODO: what this reagent does. CYFR's interfaces (cyfr::host::http,
            // storage, secrets, invoke and the rest) are its imports, each async.
            // For an authenticated API, declare a need with type api_key:<provider>,
            // fields, hosts and attach in cyfr-manifest.json, plus matching caps.egress,
            // and name the need as the connection of a cyfr:host/http request.
            // CYFR attaches the credential in the control plane; never read or set it here.
            format!("Hello, {name}!")
        }
    }

    export!(Reagent);
    """
  end

  # ============================================================================
  # WIT Files
  # ============================================================================

  # CYFR's WIT (`Prima.WIT`, the one source the Locus build sandbox
  # consumes too), in the crate's `wit/deps/cyfr-host/`.
  defp host_wit_files(base_path) do
    for {rel_segments, content} <- Prima.WIT.files(),
        do: {base_path ++ ["src", "wit" | Prima.WIT.deps_dir()] ++ rel_segments, content}
  end

  # ============================================================================
  # Next Steps
  # ============================================================================

  defp next_steps("r", reference, _template) do
    [
      "Describe what the reagent exports in src/wit/world.wit — each function's doc " <>
        "comment is the description its callers read — and implement it in src/src/lib.rs",
      "Declare the needs and caps blocks in #{Compendium.EntryPath.manifest_name()}, " <>
        "written like any other file of the entry; Aqua writes it with its source tool " <>
        "(storage defaults to none; 'data/' is shared by every reagent that declares it, so " <>
        "keep to a folder of its own, as 'data/<name>/' — declare " <>
        "'entries/' only when the reagent genuinely manages entry trees)",
      "For an authenticated API, declare a need with type api_key:<provider>, fields, " <>
        "hosts and attach, plus matching caps.egress; name that need as the connection of " <>
        "a cyfr:host/http request. CYFR attaches the credential in the control plane " <>
        "without handing it to the reagent",
      compile_step(reference)
    ]
  end

  defp next_steps("t", reference, built) when built in ["react", "vite"] do
    [
      if(built == "react",
        do: "Edit src/App.tsx to build your UI",
        else: "Edit index.html, src/main.js and src/style.css to build your UI"
      ),
      "The build installs exactly what package-lock.json pins: change a dependency in " <>
        "package.json and regenerate package-lock.json beside it (npm install " <>
        "--package-lock-only), or the build is refused",
      "Add the reagents it calls to dependencies.static in #{Compendium.EntryPath.manifest_name()}",
      "Replace #{Path.join(Compendium.Tincture.default_icon())} and " <>
        "#{Path.join(Compendium.Tincture.default_preview())} to brand the picker card " <>
        "(add up to #{Compendium.Tincture.preview_count()} previews)",
      compile_step(reference)
    ]
  end

  defp next_steps("t", _reference, _template) do
    [
      "Edit index.html, app.js, and style.css to build your UI",
      "The cyfr SDK (window.cyfr) is injected into the page — use " <>
        "cyfr.invoke(ref, function, args) to call the reagents the manifest declares",
      "Add the reagents it calls to dependencies.static in #{Compendium.EntryPath.manifest_name()}",
      "Replace #{Path.join(Compendium.Tincture.default_icon())} and " <>
        "#{Path.join(Compendium.Tincture.default_preview())} to brand the picker card " <>
        "(add up to #{Compendium.Tincture.preview_count()} previews)",
      register_step()
    ]
  end

  # The steps name what a person types and what a tool call sends, each
  # as it exists where it is called: a person edits on the Files page or
  # with `cyfr call file`, Aqua with its source tool (in-chain only). A
  # compile registers what it built, and a vanilla
  # tincture, which has nothing to compile, is registered as it is
  # written, since every write inside a unit under `entries/` is a change
  # the Compendium's projection derives at its next read
  # (`Compendium.ProjectionReconciler`); only the scan every local entry
  # takes sees files changed outside CYFR.
  @doc false
  def where_to_edit(base_path),
    do:
      "The files are under #{Path.join(base_path)}/ in the athanor's storage: edit them " <>
        "on the console's Files page or at a terminal with cyfr call file; Aqua edits them " <>
        "with its source tool"

  @doc false
  def compile_step(reference),
    do:
      "Compile: cyfr build compile #{reference}, or the build tool's compile action with " <>
        "reference '#{reference}'; a compile registers what it built"

  @doc false
  def register_step, do: "Nothing to compile or register: " <> registered_as_written()

  @doc false
  def registered_as_written,
    do:
      "a vanilla tincture is registered as it is written, and so is each change of its " <>
        "files under entries/ as it lands"

  # ============================================================================
  # Tincture Templates
  # ============================================================================

  defp tincture_index_html(name) do
    """
    <!DOCTYPE html>
    <html lang="en">
    <head>
      <meta charset="UTF-8">
      <meta name="viewport" content="width=device-width, initial-scale=1.0">
      <title>#{name}</title>
      <link rel="stylesheet" href="style.css">
    </head>
    <body>
      <div id="app">
        <h1>#{name}</h1>
        <p>Edit this tincture to build your page.</p>
        <div id="data"></div>
      </div>
      <script src="app.js"></script>
    </body>
    </html>
    """
  end

  defp tincture_app_js do
    """
    // This tincture's script. window.cyfr is injected before this script
    // runs. Call a function of a reagent the manifest declares in
    // dependencies.static, by its canonical name, with its arguments; the
    // promise resolves with the reagent's result:
    // cyfr.invoke("r:local.my-reagent", "api#greet", { name: "world" })
    //   .then((result) => console.log(result))
    //   .catch((error) => console.error(error.code, error.message))
    //
    // A declared system action, and a declared stream (close() ends it):
    // cyfr.action("tool.action", {})
    // const feed = await cyfr.stream("tool.topic", null, ({ event, data }) => console.log(event, data))
    //
    // Shell verbs: cyfr.title("…"), cyfr.close(), cyfr.open("t:local.other").
    // A secret is typed into the shell, never the page: cyfr.credential("name")
    // resolves with {saved} once the shell's prompt closes.
    //
    // On a canvas, cards.js holds the pieces that draw the cards of the thread
    // it is bound to; a module script imports them (cards.js says how).

    cyfr.ready()
    """
  end

  defp tincture_style_css do
    """
    * { box-sizing: border-box; margin: 0; padding: 0; }
    :root { color-scheme: light dark; }
    html, body { min-height: 100%; }
    body { font-family: system-ui, sans-serif; padding: 1rem; color: light-dark(#212821, #f4f5ef); background: light-dark(#f6f6f3, #1d1e1c); }
    h1 { margin-bottom: 0.5rem; }
    #data { margin-top: 1rem; }
    """
  end

  # Placeholder media files written into `public/media/` so newly scaffolded
  # tinctures show *something* in the picker before the author replaces them.
  # The discovery helper finds them via the fixed convention paths.

  defp placeholder_icon_svg do
    ~S"""
    <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 256 256" width="256" height="256">
      <rect width="256" height="256" rx="48" fill="#0b655f"/>
      <text x="128" y="160" font-family="system-ui, sans-serif" font-size="120"
            font-weight="600" fill="#ffffff" text-anchor="middle">T</text>
    </svg>
    """
  end

  defp placeholder_preview_svg do
    ~S"""
    <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 640 360" width="640" height="360">
      <rect width="640" height="360" fill="#1d1e1c"/>
      <text x="320" y="170" font-family="system-ui, sans-serif" font-size="36"
            font-weight="600" fill="#78d5c8" text-anchor="middle">Preview 1</text>
      <text x="320" y="210" font-family="system-ui, sans-serif" font-size="14"
            fill="#c9cec6" text-anchor="middle">replace with a screenshot · add preview-2.svg, preview-3.svg, …</text>
    </svg>
    """
  end

  # ============================================================================
  # The card pieces
  # ============================================================================

  # The pieces that draw the cards of the thread a canvas is bound to: one
  # ES module, the same text for every template that holds it. The kinds it
  # draws by their look are `Prima.Card.kinds/0`, written into the text when
  # this module compiles; the JS test of the pieces reads this heredoc and
  # puts the kinds in as `Prima.Card` spells them.
  @card_pieces_kinds "__KINDS__"
  @card_pieces_source ~S"""
  // The card pieces: they draw the cards of the thread this canvas is bound
  // to. `fold` takes the items of the stream cards.changes into a picture,
  // one at a time; `cards` answers the picture's cards in their order, each
  // with its jobs and its files; `drawCard`, and the pieces it is made of,
  // build one card's elements. Every text is set as text, never as markup.
  // Send on an answer and Dismiss send with cyfr.card, a press on a
  // file opens it with cyfr.show. No piece reads a card's `params`: what
  // they hold is this canvas's own to read.
  //
  //   import {EMPTY, cards, drawCard, fold} from "./cards.js"
  //   let picture = EMPTY
  //   cyfr.stream("cards.changes", null, ({event, data}) => {
  //     if (event === "resync") picture = EMPTY
  //     else if (event === "cards.changes") picture = fold(picture, data)
  //     else return
  //     list.replaceChildren(...cards(picture).map((card) => drawCard(card)))
  //   })

  // The kinds drawn by their own look; any other kind is drawn plain.
  export const KINDS = __KINDS__

  // The stream's envelope: the field that names an item, and the kind
  // that clears the picture.
  export const KEY = "id"
  export const RESET = "reset"

  // A picture holds no item.
  export const EMPTY = Object.freeze({items: new Map()})

  // `item` folded into `picture`, which is left as it was: a reset clears
  // the picture, and any other item stands in place of the one it names.
  // An item that names nothing is no item.
  export function fold(picture, item) {
    if (item === null || typeof item !== "object" || typeof item[KEY] !== "string") return picture
    if (item.kind === RESET) return EMPTY
    const items = new Map(picture.items)
    items.set(item[KEY], item)
    return {items}
  }

  // The picture's cards by their `order`, each with the jobs and the
  // files that name it, as `jobs` and `files`.
  export function cards(picture) {
    const jobsOf = new Map()
    const filesOf = new Map()
    const list = []
    for (const item of picture.items.values()) {
      const on = item.kind === "job" ? jobsOf : item.kind === "file" ? filesOf : null
      if (item.kind === "card") list.push(item)
      else if (on !== null && typeof item.card === "string") on.set(item.card, [...(on.get(item.card) ?? []), item])
    }
    return list
      .sort((a, b) => rank(a) - rank(b) || (a[KEY] < b[KEY] ? -1 : a[KEY] > b[KEY] ? 1 : 0))
      .map((card) => ({...card, jobs: jobsOf.get(card[KEY]) ?? [], files: filesOf.get(card[KEY]) ?? []}))
  }

  function rank(card) {
    return typeof card.order === "number" ? card.order : Number.MAX_SAFE_INTEGER
  }

  // One card, whole: its header, its text, who is on it, its choices, its
  // files and Dismiss. A card of a kind in KINDS carries the class
  // `card-<kind>` beside `card`; any other is drawn plain.
  export function drawCard(card, cyfr = globalThis.cyfr, doc = globalThis.document) {
    const kind = KINDS.includes(card.card_kind) ? ` card-${card.card_kind}` : ""
    const element = make(
      doc,
      "article",
      `card${kind}`,
      header(card, doc),
      body(card, doc),
      people(card, doc),
      choices(card, cyfr, doc),
      files(card, cyfr, doc),
      dismiss(card, cyfr, doc)
    )
    element.setAttribute("data-card", card[KEY])
    return element
  }

  // The title, how the card stands, and for a card with tasks inside it
  // how many of them are done.
  export function header(card, doc = globalThis.document) {
    return make(doc, "header", "card-header", make(doc, "h3", "card-title", text(card.title)), mark(card, doc), count(card, doc))
  }

  // How the card stands: open, done or dropped, and "Needs you" while it
  // waits for an answer.
  export function mark(card, doc = globalThis.document) {
    const words = {open: "Open", done: "Done", dropped: "Dropped"}
    const said = card.waits === true ? "Needs you" : words[card.stands] ?? ""
    return said === "" ? null : make(doc, "span", `card-mark card-mark-${card.waits === true ? "waits" : card.stands}`, said)
  }

  function count(card, doc) {
    if (typeof card.of !== "number" || card.of < 1) return null
    const done = typeof card.done === "number" ? card.done : 0
    return make(doc, "span", "card-count", `${done} of ${card.of} ${card.of === 1 ? "task" : "tasks"} done`)
  }

  // The card's text, when it has any.
  export function body(card, doc = globalThis.document) {
    return text(card.text) === "" ? null : make(doc, "p", "card-text", card.text)
  }

  // Who is on the card: each job's member and how the job stands, and how
  // many more jobs there are than were sent.
  export function people(card, doc = globalThis.document) {
    const jobs = card.jobs ?? []
    if (jobs.length === 0) return null
    const rows = jobs.map((job) =>
      make(doc, "li", "card-job", make(doc, "span", "card-member", text(job.member)), make(doc, "span", "card-job-state", text(job.status)))
    )
    return make(doc, "ul", "card-people", ...rows, more(card.jobs_more, doc))
  }

  // The card's choices, its words box and Send, and its answer. While the
  // card waits, a press on a choice picks it or lets it go (on a card that
  // asks one, in place of the one picked before), and Send answers the
  // card with what the form holds:
  // cyfr.card([{card, act: "answer", question, picked, words}]), the picks
  // by their place and the words as written, each left out when empty. A
  // Send that holds nothing, or words past 4,096 code points (the bound
  // CYFR counts: an emoji is one, a letter with a combining mark two;
  // a textarea's maxlength counts UTF-16 units, so the box cuts its words
  // itself), sends nothing and says so. Once answered, the
  // picked choices carry the class `picked`, and an answer in words is
  // shown below them.
  // The most an answer's words hold, in code points.
  const WORDS_MAX = 4096

  export function choices(card, cyfr = globalThis.cyfr, doc = globalThis.document) {
    const labels = Array.isArray(card.choices) ? card.choices : []
    const answer = card.answer && typeof card.answer === "object" ? card.answer : {}
    const shown = Array.isArray(answer.picked) ? answer.picked : []
    const open = card.waits === true && typeof card.question === "string"
    const picks = new Set()
    const buttons = labels.map((label, index) => {
      const button = make(doc, "button", shown.includes(label) ? "card-choice picked" : "card-choice", text(label))
      button.setAttribute("type", "button")
      if (!open) {
        button.disabled = true
        return button
      }
      button.setAttribute("aria-pressed", "false")
      button.addEventListener("click", () => {
        if (picks.has(index)) picks.delete(index)
        else {
          if (card.asks === "one") picks.clear()
          picks.add(index)
        }
        buttons.forEach((other, place) => other.setAttribute("aria-pressed", String(picks.has(place))))
      })
      return button
    })
    const words = text(answer.words) === "" ? null : make(doc, "p", "card-answer", answer.words)
    if (!open) return buttons.length === 0 && words === null ? null : make(doc, "div", "card-choices", ...buttons, words)

    const box = make(doc, "textarea", "card-words")
    box.setAttribute("aria-label", "Your answer in words")
    box.value = ""
    box.addEventListener("input", () => {
      const points = Array.from(box.value)
      if (points.length > WORDS_MAX) box.value = points.slice(0, WORDS_MAX).join("")
    })
    const said = make(doc, "p", "card-said")
    const send = make(doc, "button", "card-send", "Send")
    send.setAttribute("type", "button")
    send.addEventListener("click", () => {
      const written = text(box.value).trim()
      if (picks.size === 0 && written === "") {
        said.textContent = "Pick a choice or write an answer first."
        return
      }
      if (Array.from(written).length > WORDS_MAX) {
        said.textContent = "This answer is too long: at most 4,096 characters."
        return
      }
      said.textContent = ""
      const act = {card: card[KEY], act: "answer", question: card.question}
      if (picks.size > 0) act.picked = [...picks].sort((a, b) => a - b)
      if (written !== "") act.words = written
      cyfr.card([act])
    })
    return make(doc, "div", "card-choices", ...buttons, box, send, said)
  }

  // The files on the card, each by its name: pressed, CYFR opens it in its
  // own large view or downloads it.
  export function files(card, cyfr = globalThis.cyfr, doc = globalThis.document) {
    const list = card.files ?? []
    if (list.length === 0) return null
    const rows = list.map((file) => {
      const button = make(doc, "button", "card-file", text(file.name))
      button.setAttribute("type", "button")
      button.addEventListener("click", () => cyfr.show(file[KEY]))
      return make(doc, "li", null, button)
    })
    return make(doc, "ul", "card-files", ...rows, more(card.files_more, doc))
  }

  // Dismiss: pressed, it dismisses the card with
  // cyfr.card([{card, act: "dismiss"}]).
  export function dismiss(card, cyfr = globalThis.cyfr, doc = globalThis.document) {
    const button = make(doc, "button", "card-dismiss", "Dismiss")
    button.setAttribute("type", "button")
    button.addEventListener("click", () => cyfr.card([{card: card[KEY], act: "dismiss"}]))
    return button
  }

  function more(count, doc) {
    return typeof count === "number" && count > 0 ? make(doc, "li", "card-more", `and ${count} more`) : null
  }

  function text(value) {
    return typeof value === "string" ? value : ""
  }

  // An element of `tag` with `className`, holding `children`: strings as
  // text and elements as they are, nulls left out.
  function make(doc, tag, className, ...children) {
    const element = doc.createElement(tag)
    if (className) element.setAttribute("class", className)
    for (const child of children) {
      if (child === null) continue
      element.append(typeof child === "string" ? doc.createTextNode(child) : child)
    }
    return element
  }
  """

  @card_pieces String.replace(
                 @card_pieces_source,
                 @card_pieces_kinds,
                 Jason.encode!(Prima.Card.kinds())
               )

  # ============================================================================
  # React Tincture Templates
  # ============================================================================

  @doc """
  The template's own files for a canvas or a tincture named `name`, by
  relative path. The vanilla template's are the card pieces, `cards.js`.
  The React template's are its package manifest, the lockfile that pins
  it, its TypeScript configuration, its Vite configuration and the card
  pieces, `src/cards.js`. Every scaffold of the template ships them, and
  the `canvas` tool writes every canvas version with exactly these
  (`Compendium.Canvas`), so a React canvas's packages are the ones this
  lockfile pins.
  """
  @spec template_files(String.t(), String.t()) :: %{String.t() => String.t()}
  def template_files(_name, "vanilla"), do: %{"cards.js" => @card_pieces}

  def template_files(name, "react") when is_binary(name) do
    %{
      "package.json" => package_json(name, "tsc -b && vite build", @react_packages),
      @lockfile => lockfile(name, @react_packages),
      "tsconfig.json" => react_tsconfig(),
      "vite.config.ts" => react_vite_config(),
      "src/cards.js" => @card_pieces
    }
  end

  # The template's own files under `base_path`, in path order.
  defp own_files(base_path, name, template) do
    for {path, content} <- Enum.sort(template_files(name, template)),
        do: {base_path ++ String.split(path, "/"), content}
  end

  defp react_tincture_files(base_path, name, version, template) do
    [
      {base_path ++ [Compendium.EntryPath.manifest_name()],
       tincture_manifest_for(name, version, template)}
    ] ++
      own_files(base_path, name, "react") ++
      [
        {base_path ++ ["index.html"], react_index_html(name)},
        {base_path ++ ["src", "main.tsx"], react_main_tsx()},
        {base_path ++ ["src", "App.tsx"], react_app_tsx(name)},
        {base_path ++ ["src", "index.css"], tincture_style_css()},
        {base_path ++ Compendium.Tincture.default_icon(), placeholder_icon_svg()},
        {base_path ++ Compendium.Tincture.default_preview(), placeholder_preview_svg()}
      ]
  end

  # `tsc -b` only type-checks: Vite bundles the sources, and a `.js` file
  # tsc wrote beside a `.tsx` one would be bundled in its place, since Vite
  # resolves `./App` to `.js` first. The build info `tsc -b` keeps goes
  # under `node_modules/`, which no version holds. `allowJs` lets a source
  # import the card pieces, `src/cards.js`, which it reads without checking.
  defp react_tsconfig do
    safe_encode_pretty(%{
      compilerOptions: %{
        target: "ES2020",
        module: "ESNext",
        lib: ["ES2020", "DOM", "DOM.Iterable"],
        jsx: "react-jsx",
        allowJs: true,
        moduleResolution: "bundler",
        types: ["vite/client"],
        strict: true,
        noUnusedLocals: true,
        noUnusedParameters: true,
        noFallthroughCasesInSwitch: true,
        skipLibCheck: true,
        noEmit: true,
        tsBuildInfoFile: "./node_modules/.tmp/tsconfig.tsbuildinfo"
      },
      include: ["src"]
    })
  end

  defp react_vite_config do
    ~S"""
    import { defineConfig } from "vite";
    import react from "@vitejs/plugin-react";

    export default defineConfig({
      plugins: [react()],
      base: "./",
      build: {
        outDir: "dist",
        emptyOutDir: true,
        target: "esnext",
      },
    });
    """
  end

  defp react_index_html(name) do
    """
    <!DOCTYPE html>
    <html lang="en">
    <head>
      <meta charset="UTF-8">
      <meta name="viewport" content="width=device-width, initial-scale=1.0">
      <title>#{name}</title>
    </head>
    <body>
      <div id="root"></div>
      <script type="module" src="/src/main.tsx"></script>
    </body>
    </html>
    """
  end

  defp react_main_tsx do
    ~S"""
    import { StrictMode } from "react";
    import { createRoot } from "react-dom/client";
    import App from "./App";
    import "./index.css";

    createRoot(document.getElementById("root")!).render(
      <StrictMode>
        <App />
      </StrictMode>
    );
    """
  end

  defp react_app_tsx(name) do
    """
    import { useState, useEffect } from "react";

    // window.cyfr, injected before the page's scripts run.
    declare const cyfr: {
      readonly frame: string | null;
      readonly public: { athanor: string; publisher: string; name: string } | null;
      invoke(ref: string, fn: string, args?: Record<string, unknown>): Promise<unknown>;
      action(name: string, args?: Record<string, unknown>): Promise<unknown>;
      stream(
        name: string,
        subject: string | null,
        onEvent: (event: { id: number | null; event: string; data: unknown }) => void
      ): Promise<{ close(): void; closed: Promise<void> }>;
      open(ref: string): void;
      close(): void;
      title(title: string): void;
      ready(): void;
      credential(name: string): Promise<{ saved: boolean }>;
    };

    export default function App() {
      const [data, setData] = useState<Record<string, unknown> | null>(null);

      useEffect(() => {
        // Call a function of a reagent the manifest declares in
        // dependencies.static; the promise resolves with the reagent's result:
        // cyfr.invoke("r:local.my-reagent", "api#greet", { name: "world" })
        //   .then((result) => setData({ greeting: result }))
        //   .catch((error) => console.error(error.code, error.message));
        //
        // On a canvas, ./cards.js holds the pieces that draw the cards of the
        // thread it is bound to (cards.js says how).
        cyfr.ready();
        setData(null);
      }, []);

      return (
        <div>
          <h1>#{name}</h1>
          <p>Edit src/App.tsx to build your UI.</p>
          {data && <pre>{JSON.stringify(data, null, 2)}</pre>}
        </div>
      );
    }
    """
  end

  # ============================================================================
  # Vite Tincture Templates
  # ============================================================================

  defp vite_tincture_files(base_path, name, version, template) do
    [
      {base_path ++ [Compendium.EntryPath.manifest_name()],
       tincture_manifest_for(name, version, template)},
      {base_path ++ ["package.json"], package_json(name, "vite build", @vite_packages)},
      {base_path ++ [@lockfile], lockfile(name, @vite_packages)},
      {base_path ++ ["vite.config.js"], vite_config()},
      {base_path ++ ["index.html"], vite_index_html(name)},
      {base_path ++ ["src", "main.js"], vite_main_js(name)},
      {base_path ++ ["src", "style.css"], tincture_style_css()},
      {base_path ++ Compendium.Tincture.default_icon(), placeholder_icon_svg()},
      {base_path ++ Compendium.Tincture.default_preview(), placeholder_preview_svg()}
    ]
  end

  defp vite_config do
    ~S"""
    import { defineConfig } from "vite";

    export default defineConfig({
      base: "./",
      build: {
        outDir: "dist",
        emptyOutDir: true,
        target: "esnext",
      },
    });
    """
  end

  defp vite_index_html(name) do
    """
    <!DOCTYPE html>
    <html lang="en">
    <head>
      <meta charset="UTF-8">
      <meta name="viewport" content="width=device-width, initial-scale=1.0">
      <title>#{name}</title>
    </head>
    <body>
      <div id="app"></div>
      <script type="module" src="/src/main.js"></script>
    </body>
    </html>
    """
  end

  defp vite_main_js(name) do
    """
    import "./style.css";

    const app = document.getElementById("app");
    app.innerHTML = "<h1>#{name}</h1><p>Edit src/main.js to build your UI.</p>";

    // window.cyfr is injected before this module runs. Call a function of a
    // reagent the manifest declares in dependencies.static; the promise
    // resolves with the reagent's result:
    // cyfr.invoke("r:local.my-reagent", "api#greet", { name: "world" })
    //   .then((result) => console.log(result))
    //   .catch((error) => console.error(error.code, error.message));
    //
    // A declared system action, and a declared stream (close() ends it):
    // cyfr.action("tool.action", {});
    // const feed = await cyfr.stream("tool.topic", null, ({ event, data }) => console.log(event, data));
    //
    // Shell verbs: cyfr.title("…"), cyfr.close(), cyfr.open("t:local.other").
    // A secret is typed into the shell, never the page: cyfr.credential("name")
    // resolves with {saved} once the shell's prompt closes.

    cyfr.ready();
    """
  end

  # ============================================================================
  # Package manifests and their lockfiles
  # ============================================================================

  defp package_json(name, build, packages) do
    safe_encode_pretty(
      Map.merge(
        %{
          "name" => name,
          "private" => true,
          "type" => "module",
          "scripts" => %{"dev" => "vite", "build" => build, "preview" => "vite preview"}
        },
        packages
      )
    )
  end

  # The lockfile for `packages`: its root names the same dependencies the
  # package manifest does, which is what `npm ci` holds the two to, and its
  # packages are the closure of those dependencies, in path order.
  defp lockfile(name, packages) do
    roots = packages |> Map.values() |> Enum.flat_map(&Map.keys/1)
    paths = @lock_packages |> closure(roots) |> Enum.sort()

    entries =
      [{"", Map.put(packages, "name", name)} | Enum.map(paths, &{&1, @lock_packages[&1]})]

    safe_encode_pretty(
      Jason.OrderedObject.new([
        {"name", name},
        {"lockfileVersion", 3},
        {"requires", true},
        {"packages", Jason.OrderedObject.new(entries)}
      ])
    )
  end

  # Node's resolution: a package's dependency is the nearest `node_modules`
  # entry of that name, looking outward from the package's own directory.
  defp closure(lock, roots) do
    Enum.reduce(roots, MapSet.new(), fn root, seen ->
      visit(lock, resolve(lock, "", root), seen)
    end)
  end

  defp visit(_lock, nil, seen), do: seen

  defp visit(lock, path, seen) do
    if MapSet.member?(seen, path) do
      seen
    else
      entry = Map.fetch!(lock, path)

      deps =
        Map.keys(Map.merge(entry["dependencies"] || %{}, entry["optionalDependencies"] || %{}))

      Enum.reduce(deps, MapSet.put(seen, path), &visit(lock, resolve(lock, path, &1), &2))
    end
  end

  defp resolve(lock, from, name) do
    candidate = if from == "", do: "node_modules/" <> name, else: from <> "/node_modules/" <> name

    cond do
      Map.has_key?(lock, candidate) -> candidate
      from == "" -> nil
      true -> resolve(lock, parent(from), name)
    end
  end

  defp parent(path) do
    case :binary.matches(path, "/node_modules/") do
      [] -> ""
      matches -> binary_part(path, 0, matches |> List.last() |> elem(0))
    end
  end
end
