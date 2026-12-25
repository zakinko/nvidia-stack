# nvidia-stack

NVIDIA のドライバ、CUDA、DOCA、DCGM、Fabric Manager を、組み合わせを選んでまとめて入れるスクリプトです。
対応 OS は EL9 (RHEL / Rocky / AlmaLinux)、EL10、Ubuntu 24.04 (いずれも x86_64) です。

*Installs a chosen combination of NVIDIA driver, CUDA, DOCA, DCGM and Fabric Manager on EL9, EL10 and Ubuntu 24.04. It is not an NVIDIA product and comes with no warranty.*

> **まだ GPU の実機では試していません。** 確認したのは、実行内容の表示とパッケージ名までです。本番機で使う前に、検証機で試してください。

## 使い方

```bash
./nvidia-stack.sh list            # 選べるバージョンを表示
./nvidia-stack.sh menu            # 対話で選んで、実行内容を表示
./nvidia-stack.sh plan            # 実行するコマンドを表示 (何も変更しない)
sudo ./nvidia-stack.sh install    # 導入。終わったら再起動
sudo ./nvidia-stack.sh check      # 再起動後の確認 (バージョン、ファームウェア、サービス)
```

例: R580 と CUDA 13.4 を HGX 向けに入れる

```bash
sudo ./nvidia-stack.sh install --driver 580 --cuda 13-4 --hgx yes
```

## 選べるもの

既定は、新しい方の LTS です。CUDA には LTS がないので、最新を入れます。

| 項目 | 既定 | ほかの選択肢 |
|---|---|---|
| `--driver` | `620` (LTS、2029/9 まで) | `580` (LTS、2028/6 まで)、`595` (2027/3 まで) |
| `--doca` | `3.6-lts` | `3.2-lts`、`latest`、`none` |
| `--cuda` | `latest` | `13-0`～`13-5`、`none`。EL9 と Ubuntu は `12-5`、`12-6`、`12-8`、`12-9` も可 |
| `--dcgm` | `yes` | `no` |
| `--hgx` | `auto` | `yes`、`no` (Fabric Manager と NVLSM) |

- ドライバはオープンカーネルモジュール版で、画面表示用の部品は入れません。
- ドライバは選んだ系統に固定します。別の系統が入っているときは、入れ替えずに止まります。
- NVSwitch を積んだサーバ (HGX B200 など) では `--hgx yes` を指定してください。`auto` は見分けられないことがあります。

## ネットにつながらないサーバに入れる

選んだ組み合わせに必要なパッケージだけを、依存先も含めて集めて持ち込めます。リポジトリ全体の複製ではありません。

1. ネットにつながる、**対象と同じ OS** の使い捨ての VM かコンテナで集めます (リポジトリの追加で、その環境の設定が変わります)。`--kernel` には、対象のサーバで `uname -r` を実行した結果を入れます。

   ```bash
   sudo ./nvidia-stack.sh download --dir /tmp/pkgs --hgx yes --kernel 5.14.0-687.15.1.el9_8.x86_64
   ```

2. `/tmp/pkgs` を対象のサーバにコピーして、入れます。バージョンの選択は、集めたときのものを使います。

   ```bash
   cd /path/to/pkgs
   bash nvidia-stack.sh plan --offline "$PWD"
   sudo bash nvidia-stack.sh install --offline "$PWD"
   ```

- 入れる前に、コピーしたファイルが壊れていないかを SHA-256 で確かめます。OS かカーネルが違うときは止まります。
- 導入中は、そのフォルダだけを使います。ほかのリポジトリは見に行きません。
- 容量は数 GB です。CUDA を含めないなら `--cuda none` で小さくなります。
- GPU と NIC のファームウェアは含みません。

## ファームウェア

- **GPU / HGX**: バージョンを表示するだけで、書き換えません。サーバベンダが指定するものを使ってください。
- **NIC**: `nic-fw` で更新できるのは、NVIDIA ブランドのカード (PSID が `MT_` で始まるもの) だけです。OEM のカードが 1 枚でもあれば止まります。

## サーバのファームウェア (`server-fw.sh`)

`dmidecode` で機種を見分けて、BIOS、BMC、HGX 基板、RAID、NIC などのファームウェアを集めて当てます。

```bash
sudo ./server-fw.sh detect                      # 機種と今のバージョン
./server-fw.sh list --model XE9780              # ベンダが公開している最新の一覧
sudo ./server-fw.sh collect --dir /tmp/fw       # 集めて、ベンダの SHA-256 と照合
sudo ./server-fw.sh update --dir /tmp/fw        # 当てる (確認あり)
```

| | Dell | Supermicro |
|---|---|---|
| 機種の判別 | ○ | ○ |
| 一覧と収集 | ○ (Dell の公開カタログ) | 公開カタログがないため、入手先を表示 |
| 適用 | ○ (HGX 基板は下の注意を参照) | 未対応 |

- **HGX 基板 (Dell):** Windows 用の形式しかないため、集めるところまでです。iDRAC の Web 画面から当ててください。
- **適用の判断:** Dell のパッケージが自分で行う確認 (`-c`) で、当てられると出たものだけを当てます。古いバージョンに戻すことと、自動の再起動はしません。
- **RAID カード:** `perccli2` (PERC12 以降) か `perccli` (それより前) でアレイを確認し、すべて正常なときだけ当てます。確認できないときは飛ばします。
- **ディスク:** 既定では対象外です。`--only disk` で指定できます。
- ファームウェアの更新は、失敗するとサーバが起動しなくなることがあります。サポートのある機械では、先にベンダに確認してください。

## 注意

- 選べる組み合わせでも、サーバベンダのサポート対象とは限りません。ベンダが指定するバージョンを先に確認してください。
- Secure Boot が有効なときは、DKMS の鍵を登録するまでドライバが読み込まれません。
- HGX B200 / B300 の Fabric Manager には `ib_umad` モジュールが必要です。DOCA とカーネルの組み合わせによっては含まれないことがあり、そのときは警告を出します。

## テスト

```bash
bash tests/run.sh
bash tests/fw.sh
```

GitHub Actions では、各 OS のコンテナで NVIDIA のリポジトリを登録し、パッケージの依存関係が解決できるかも確かめます。オフライン用は、集めたあとにネットを切ったコンテナで確かめます。

## 参考にした資料

- [NVIDIA Driver Installation Guide](https://docs.nvidia.com/datacenter/tesla/driver-installation-guide/index.html)
- [Supported Drivers and CUDA Toolkit Versions](https://docs.nvidia.com/datacenter/tesla/drivers/supported-drivers-and-cuda-toolkit-versions.html)
- [CUDA Installation Guide for Linux](https://docs.nvidia.com/cuda/cuda-installation-guide-linux/)
- [Fabric Manager User Guide](https://docs.nvidia.com/datacenter/tesla/fabric-manager-user-guide/index.html)
- [DCGM Getting Started](https://docs.nvidia.com/datacenter/dcgm/latest/user-guide/getting-started.html)
- [DOCA-Host Installation and Upgrade](https://networking-docs.nvidia.com/doca/archive/3-6-1/doca-host-installation-and-upgrade)

## ライセンス

MIT
