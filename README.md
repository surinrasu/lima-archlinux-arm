# lima-archlinux-arm

Build Arch Linux images and templates for Lima on Arm Linux or macOS.

## Usage

```shell
limactl start "$(
curl -fsSL https://github.com/surinrasu/lima-archlinux-arm/releases/latest/download/manifest-latest.json |
jq -r --arg arch "$(uname -m)" '
    .images[]
    | select(.arch == "aarch64") # or `x86_64`
    | .templates[]
    | select(.vm_type == "qemu"  and .rosetta == false) # or `vz`
    | .url
  '
)"
```

## Build

`mise` is needed for tool installation and task execution.

> [!NOTE]
> On Apple Silicon, the local `x86_64` container path is valid but noticeably slower

Copy [mise.local.example.toml](mise.local.example.toml) to `mise.local.toml` and adjust the local Docker socket, then:

```shell
mise trust
mise install
mise run check

mise run build:aarch64 # or add a `:compressed` for lzma compression
mise run template:aarch64:local # or `:release` for Github release
# or
mise run template:x86_64:local 
```

It may take more than 4 GiB for the raw image and converted artifacts.

Run `mise tasks ls` for the full task list.

## Agriculture

```mermaid
flowchart TD
    trigger["Scheduled or manual trigger"] --> upstream["check-upstream.sh<br/>hash upstream repo DB metadata"]
    upstream -->|changed| dispatch["repository_dispatch<br/>build-images"]
    dispatch --> prepare["prepare job<br/>timestamp + upstream snapshot"]
    prepare --> build_arm["build job: aarch64"]
    prepare --> build_x86["build job: x86_64"]
    build_arm --> image_arm["create-image.sh<br/>img + qcow2 + vmdk + metadata"]
    build_x86 --> image_x86["create-image.sh<br/>img + qcow2 + vmdk + metadata"]
    image_arm --> template_arm["create-archlinux-template.sh<br/>qemu / vz / vz-rosetta"]
    image_x86 --> template_x86["create-archlinux-template.sh<br/>qemu"]
    template_arm --> release["GitHub Release<br/>snapshot-&lt;timestamp&gt;<br/>manifest-latest.json"]
    template_x86 --> release
    release --> users["Lima users consume<br/>template + image"]
```

## License

This project is a modified derivative of [SuperGregM/archlinux-arm-lima](https://github.com/SuperGregM/archlinux-arm-lima).

The original work is provided under the MIT License. The required original copyright notice and permission notice are preserved in this repository in accordance with the license terms.

For full license text, see the [LICENSE-ORIGIN](./LICENSE-ORIGIN) file.

This program is free software: you can redistribute it and/or modify it under the terms of the GNU Lesser General Public License as published by the Free Software Foundation, either version 3 of the License, or (at your option) any later version.

This program is distributed in the hope that it will be useful, but WITHOUT ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the GNU Lesser General Public License for more details.

You should have received a copy of the GNU Lesser General Public License along with this program. If not, see <https://www.gnu.org/licenses/>.
