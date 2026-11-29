# pi3B-wifi-bridge

Raspberry Pi 3 Model B+ を、5GHz Wi-Fi を受けて有線LANに出す中継機にする。下流の機器は UniFi の DHCP から上流と同じサブネットのアドレスをもらうので、二重NATにならない。仕様は [SPEC.md](SPEC.md) にある。

初回は「構成」から「セットアップ」まで通して読む。「動かないとき」と「制約」は困ったときに引けばよい。

## 構成：ラズパイは NAT せず、ARP の代理応答と DHCP の中継だけを行う

Wi-Fi のクライアントは、自分以外の MAC アドレスを送信元にしたフレームを AP に送れない。そのため `wlan0` と `eth0` を `br0` で束ねる普通のブリッジは作れない。代わりに次の2つを組み合わせ、L2 ブリッジのように見せる。

- **parprouted**: 片側の ARP 問い合わせにラズパイが代理で答え（Proxy ARP）、見つけた端末ごとに /32 のホストルートを張る。上流から見ると、下流の端末はすべてラズパイの MAC の先にいるように見える
- **dhcp-helper**: `eth0` に届いた DHCP 要求を上流の UniFi へ中継し、返ってきた応答を `eth0` に戻す

```
[UniFi GW / DHCP] ── [UniFi AP] ~~ 5GHz ~~ wlan0 [Raspberry Pi 3B+] eth0 ── [スイッチ] ── 有線端末
                                            192.168.1.50          192.168.1.50/32
                                                                  (wlan0 のアドレスを複製)
```

`eth0` には `wlan0` と同じ IPv4 アドレスを /32 で載せる。parprouted と dhcp-helper が `eth0` 側で動くにはアドレスが要るが、サブネットごと載せると経路が重複するので /32 にしている。`wlan0` のアドレスが変わったら `wifi-bridge.sh` が追従し、parprouted と dhcp-helper を再起動する。

parprouted は、下流の機器が出した ARP を見て初めてその機器を覚える。固定 IP の PLC やセンサーのように自分からほとんど通信しない機器は、覚えられるまで上流から届かない。ブリッジを張り直すたびに覚えた機器はリセットされるので、`wifi-bridge.sh` は parprouted を起動した直後と、その後 `DOWNSTREAM_SCAN_INTERVAL` 秒（既定 300 秒）ごとに、`arp-scan` で eth0 側のアドレス範囲を走査する。答えた機器はその場で parprouted に覚えられる。`/22` の 1,024 アドレスでも数秒で終わり、問い合わせは eth0 の外に出ない。

Pi 3B+ の内蔵 Wi-Fi（ドライバは brcmfmac）には、ARP を Wi-Fi チップ側で処理する機能（ARP オフロード）があり、普段は有効になっている。有効なままだと、Pi 自身の IP 以外を問い合わせる ARP がチップで落とされ、上流の機器が下流の機器の MAC を引けなくなる。症状は、数秒の通信停止が 10 秒おきくらいに起きることで、ping の最大が数秒に跳ね、BACnet のような読み取りがタイムアウトする。ドライバはインターフェースがプロミスキャスモードのときだけこの機能を切るので、`wifi-bridge.sh` は起動時に wlan0 をプロミスキャスモードにする。あわせてカーネルの Proxy ARP を wlan0 だけで有効にし、parprouted が答えないユニキャストの ARP（Linux が MAC を確かめ直すときに送るもの）にもカーネルが答えるようにしている。

機器を探す通信は別の仕組みで通す。ECHONET Lite（KOIZUMI やパナソニックの照明・家電）、SSDP（UPnP）、BACnet/IP（LOYTEC の DALI ゲートウェイなどビル設備）は、アプリがブロードキャストやマルチキャストで呼びかけ、機器が答える。BACnet は答え（I-Am）もブロードキャストで返すことが多い。ブリッジはユニキャストしか運ばないので、呼びかけが LAN ケーブル側に届かず、アプリから機器が見えない。そこで `wifi-bridge-bcast-relay.py` が、`BCAST_RELAY_PORTS` に挙げたポート宛ての UDP ブロードキャストとマルチキャストを、反対側のインターフェースへ写す。IP パケットは送信元アドレスも含めて書き換えず、Ethernet ヘッダだけを付け替える。そのため機器はアプリへ直接答えられ、その返事はブリッジをそのまま通る。Pi 自身が送ったフレームは写さないので、ループはしない。

`wifi-bridge.sh` は 5GHz 接続の見張りも兼ねる。NetworkManager は認証に一度失敗した接続を自動接続の対象から外すので、Imager が作った予備の接続（2.4GHz でもつながる）に落ちると、そのまま戻らない。そこで、予備の接続を使っているあいだは `UPLINK_RETRY_INTERVAL` 秒（既定 600 秒）ごとにスキャン結果を見て、5GHz の SSID が見えていれば `wifi-bridge-uplink` に切り替え直す。見えていなければ何もしないので、5GHz の AP が止まっているときに毎回切断が起きることはない。

## 配線

1. ラズパイの有線LANポートとスイッチ（または端末）を LAN ケーブルでつなぐ
2. 電源は 5V/2.5A 以上のアダプタを使う。電圧不足になると Wi-Fi が不安定になる

## UniFi 側で先にやっておくこと

| 項目 | 設定 | 理由 |
| --- | --- | --- |
| SSID | 5GHz を有効にした SSID を用意する。VLAN に入れたいときは、その VLAN を割り当てた SSID を使う | ラズパイはその SSID の VLAN にタグなしで参加し、下流にもタグなしで流す |
| セキュリティ | WPA2 Personal（WPA2/WPA3 混在なら可） | Pi 3B+ の内蔵 Wi-Fi は WPA3 のみの SSID に安定して接続できない |
| 5GHz チャネル | W52（36〜48ch）を推奨 | W53/W56 は DFS（レーダー検知による待機・チャネル変更）で数十秒〜数分切れることがある |
| 国設定 | サイトの Country を Japan にする | 米国のままだと AP が 5GHz に 149ch などを選び、JP 設定の Pi が 5GHz につなげず 2.4GHz に落ちる。Pi の規制ドメインも AP の国コードに引きずられて US に変わる |
| DHCP の払い出し範囲 | Pi に固定するアドレスを範囲の外に置く | Pi は `.env` の `WLAN_ADDRESS` で自分のアドレスを固定する。範囲の中だと、UniFi が同じアドレスを別の機器に配ることがある |
| Client Device Isolation / Proxy ARP 系のAP設定 | その SSID では無効にしておく | AP 側が ARP を代理応答・遮断すると、下流端末あての通信が届かない場合がある |

UniFi の画面上では、下流の有線端末がラズパイと同じ MAC で表示されることがある。DHCP のリース自体は端末ごとの MAC（DHCP パケット内の chaddr）で払い出される。

## セットアップ

前提は Raspberry Pi OS Lite（Bookworm 以降）で、ネットワーク管理は NetworkManager。Raspberry Pi Imager で書き込むときに SSH を有効にし、同じ SSID を設定しておくと、初回から Wi-Fi 経由で SSH できる。

```sh
sudo apt-get install -y git
git clone <このリポジトリのURL> ~/pi3B-wifi-bridge
cd ~/pi3B-wifi-bridge
cp .env.example .env
chmod 600 .env
nano .env          # WIFI_SSID と WIFI_PSK を入れる
sudo ./setup.sh
sudo ./status.sh   # 状態を確認する
```

`setup.sh` は次を順に行う。何度実行しても同じ状態に収束するので、`.env` を変えたら再実行すればよい。

1. `parprouted` `dhcp-helper` `iw` `arp-scan` を入れ、パッケージ標準の `dhcp-helper.service` を止めて mask する（全インターフェースで中継してしまうため）
2. `raspi-config` で Wi-Fi の国コードを `JP` にする
3. `/etc/default/wifi-bridge` を生成し、`wifi-bridge.sh` と systemd ユニット、`ip_forward` の sysctl を配置する
4. NetworkManager に `eth0` を管理させないようにし、`wlan0` 用の接続 `wifi-bridge-uplink` を keyfile で書く（5GHz 固定・省電力オフ・優先度 100）
5. `wifi-bridge.service` と `wifi-bridge-dhcp-helper.service` を有効にして起動する

Wi-Fi 経由の SSH で実行すると、接続先の切り替えで一度切れることがある。そのときは 30 秒ほど待って入り直す。

### `.env` の項目

| 変数 | 既定値 | 内容 |
| --- | --- | --- |
| `WIFI_SSID` / `WIFI_PSK` | なし（必須） | 接続先の SSID とパスフレーズ |
| `WIFI_COUNTRY` | `JP` | 国コード |
| `WIFI_BAND` | `a` | `a` は 5GHz 固定、`bg` は 2.4GHz 固定、空なら自動 |
| `WIFI_HIDDEN` | `false` | ステルス SSID なら `true` |
| `WIFI_KEY_MGMT` | `wpa-psk` | WPA3 を試す場合は `sae` |
| `WLAN_IF` / `ETH_IF` | `wlan0` / `eth0` | インターフェース名 |
| `DHCP_SERVER` | 空 | 空なら `wlan0` にブロードキャストで中継。UniFi GW の IP を入れるとユニキャストで中継する |
| `ENABLE_MDNS_REFLECTOR` | `false` | `true` で avahi-daemon を mDNS リフレクタとして動かす |
| `CHECK_INTERVAL` | `10` | `wlan0` のアドレス変化を確認する間隔（秒） |
| `WLAN_ADDRESS` / `WLAN_GATEWAY` / `WLAN_DNS` | 空（DHCP） | Pi の `wlan0` のアドレスを固定するときに、`192.168.68.15/22` のような CIDR 形式で書く。DNS が空ならゲートウェイを使う |
| `DOWNSTREAM_SCAN_INTERVAL` | `300` | eth0 側を ARP で走査する間隔（秒）。`0` で止める |
| `BCAST_RELAY_PORTS` | `3610 1900 47808` | ブロードキャスト・マルチキャストを中継する UDP ポート。3610 は ECHONET Lite、1900 は SSDP、47808 は BACnet/IP。空にすると中継しない |
| `BCAST_RELAY_GROUPS` | `224.0.23.0 239.255.255.250` | 参加して中継するマルチキャストグループ（ECHONET Lite と SSDP） |
| `UPLINK_RETRY_INTERVAL` | `600` | 予備の接続に落ちたとき、5GHz の接続に戻れるか試す間隔（秒） |
| `CPU_MAX_FREQ` | 空（`.env.example` では `900`） | CPU の最大クロック（MHz）。`config.txt` に書くので再起動が要る |
| `DISABLE_BLUETOOTH` | `false`（`.env.example` では `true`） | Bluetooth を止める。ブリッジでは使わない |

`WIFI_PSK` には、パスフレーズの代わりに 64 桁の 16 進数の鍵も書ける。Raspberry Pi Imager で Wi-Fi を設定した場合、OS にはこちらの形で保存されている。そこから取り出すときは `sudo nmcli --escape no -s -g 802-11-wireless-security.psk connection show <接続名>` を使う。`-s` を付け忘れると伏せ字の `********` が返り、それを `.env` に書くと 4-way ハンドシェイクに失敗する。

`setup.sh` は `config.txt` の末尾に `# BEGIN wifi-bridge` から `# END wifi-bridge` までのブロックを書き、再実行のたびにブロックごと置き換える。ブロックの外は触らない。変更があったときは最後に再起動を促すので、`sudo reboot` で反映する。

SSID やパスフレーズに `\` や `;` を含む場合、NetworkManager の keyfile 形式で別の意味に解釈されることがある。うまくつながらないときは `/etc/NetworkManager/system-connections/wifi-bridge-uplink.nmconnection` を確認する。

## ファイル構成

| パス | 役割 |
| --- | --- |
| `setup.sh` | セットアップ本体。root で実行する |
| `status.sh` | 国コード・リンク状態・アドレス・ホストルート・サービス状態・ログをまとめて表示する |
| `.env.example` | `.env` のテンプレート。`.env` 自体は `.gitignore` 済み |
| `files/usr/local/sbin/wifi-bridge.sh` | `wlan0` のアドレスを `eth0` に複製し、parprouted を監視・再起動する常駐スクリプト |
| `files/usr/local/sbin/wifi-bridge-bcast-relay.py` | 機器探しのブロードキャスト・マルチキャストを両側に写す中継プログラム |
| `files/etc/systemd/system/*.service` | 上記 2 つのプログラムと dhcp-helper の systemd ユニット |
| `files/etc/sysctl.d/90-wifi-bridge.conf` | `net.ipv4.ip_forward = 1` |

## 動かないとき

- **下流の端末に IP が来ない** → `journalctl -u wifi-bridge-dhcp-helper` で中継のログを見る。ブロードキャストが届かない環境なら `.env` の `DHCP_SERVER` に UniFi GW の IP を入れて `setup.sh` を再実行する
- **下流の固定 IP の機器に上流から届かない** → `journalctl -u wifi-bridge` に「scanned … host(s) answered」が出ているか、`ip -4 route show dev eth0` にその機器のアドレスがあるかを見る。無ければ、その機器が ARP に答えていないか、Pi と違うサブネットに設定されている
- **アプリから下流の機器が見つからない**（IP は取れていて ping は通る） → アプリの検索がブロードキャストかマルチキャストで、そのポートが中継されていない。上の「制約」の手順で使われたポートを調べて `BCAST_RELAY_PORTS` に足す
- **上流から下流の機器への通信が数秒ずつ止まる**（ping の平均は小さいのに最大が数秒） → `ip -d link show wlan0` に `promiscuity 1` 以上が出ているか、`/proc/sys/net/ipv4/conf/wlan0/proxy_arp` が `1` かを見る。どちらかが外れていると、上流の機器の ARP が約 10 秒おきに失敗する。上流の機器で `ip -ts monitor neigh` を見ると、その機器の行が `PROBE` → `FAILED` を繰り返している
- **IP は来るが通信できない** → `sudo ./status.sh` で、`eth0` に /32 のアドレスが載っているか、端末あてのホストルート（`192.168.1.x dev eth0`）があるか、`ip_forward = 1` かを確認する
- **5GHz につながらない** → `iw reg get` が `country JP` になっているかを見る。`00`（未設定）のままだと 5GHz の多くのチャネルが使えない
- **CPU が 600MHz から上がらない** → `vcgencmd get_throttled` の下位の桁が `0x5` なら電圧不足で絞られている。電源アダプタ（5V/2.5A 以上）と USB ケーブルを替える。`0x0` になれば解消している
- **2.4GHz でつながっている**（`status.sh` の `freq` が 24xx） → まず `journalctl -u wifi-bridge` に「switching back」や「not in range」が出ているかを見る。「not in range」が続くなら、5GHz の SSID が Pi から見えていない。UniFi の国設定とチャネルを確かめる
- **ときどき数十秒切れる** → UniFi 側のチャネルが W53/W56 なら DFS の可能性が高い。W52 に寄せる
- **SD カードが壊れた** → OS を書き直し、このリポジトリを clone して `.env` を置き、`setup.sh` を流せば元に戻る。`.env` はリポジトリに入らないので、パスワード管理ツールなど別の場所に控えておく

## 制約

- **IPv4 のみ**。IPv6 の RA や DHCPv6 は下流へ届かないので、下流の端末は IPv4 だけで通信する
- **ブロードキャスト・マルチキャストは、指定したものしか越えない**。越えるのは `BCAST_RELAY_PORTS` のポート（既定は ECHONET Lite、SSDP、BACnet/IP）と、`ENABLE_MDNS_REFLECTOR=true` にしたときの mDNS だけ。ほかの仕組みで機器を探すアプリなら、Pi で `tcpdump -n -i wlan0 'udp and (ether broadcast or ether multicast)'` を流しながらアプリで検索し、使われたポートを `BCAST_RELAY_PORTS` に足す。Wake-on-LAN は通らない
- **速度は実測で数十〜100Mbps 程度の見込み**。Pi 3B+ の有線LANは USB 2.0 経由で実効 300Mbps 前後が上限で、内蔵 Wi-Fi はそれより遅い
- **UniFi で下流端末を MAC ごとに識別・制御する機能は効きにくい**。上流から見える MAC がラズパイのものになるため
- 2026-11-18 に Pi 3B+（Debian 13 trixie）で、上流側の接続・サービスの自動起動・再起動後の復帰を確認した。2026-11-27 に UniFi（U7 Lite、5GHz 36ch）配下で、下流の機器 2 台に上流から ping が通ること、固定 IP、2.4GHz に落ちたあと 5GHz に自動で戻ることを確認した
