# pit

Object Pascal([Puy](https://github.com/puy-lang/puy))だけで書いた、Git 互換のコマンドライン・ツール。
リポジトリの形式は Git と同じなので、同じリポジトリを `git` と `pit` で交互に操作できる。

目的は Puy の実用性の検証。結果は [REPORT.md](REPORT.md) にまとめた。

## 使い方

[Releases](https://github.com/tokibito/pit/releases) の zip(Linux、macOS、Windows の x64 と arm64)を展開すると、`pit` をそのまま使える。

- macOS 版は ad-hoc 署名だけで、Apple の公証を受けていない。ブラウザーでダウンロードしたものは起動を止められるので、
  展開した所で `xattr -d com.apple.quarantine ./pit` を実行してから使う。
- Windows 版は署名がなく、SmartScreen の警告が出ることがある。

ソースからビルドするには次のようにする(Windows では `install.ps1` を使う)。

```
curl -fsSL https://github.com/puy-lang/puy/releases/download/v0.4.0/install.sh | PUY_VERSION=0.4.0 sh
export PATH="$HOME/.puy/bin:$PATH"
puy build
dist/linux-x64/pit init demo
```

引数は `git` と同じ。約 110 のコマンドに対応する。一覧と、対応しないもの、`git` との違いは REPORT.md にある。
`git` は要らない。エディター、フック、ssh、gpg などは、`git` と同じく設定に従って呼ぶ。

GitHub の https の URL で認証するには、認証情報ヘルパーを決めておく。`store`(ファイル)と `cache`(メモリー、Windows 以外)は内蔵で、
OS のもの(`osxkeychain`、`manager` など)も入れてあれば使える。

```
pit config --global credential.helper store
pit clone https://github.com/OWNER/REPO
```

動作は Linux(x64)、macOS(arm64)、Windows(x64)で、CI により確かめている。ほかはビルドだけ。Windows でフックやシェルのエイリアスを使うには、
Git for Windows などの `sh` が要る。

## 開発

```
puy fmt --check
puy build && puy test    # テストは dist/linux-x64/pit を動かし、git と結果を比べる
PIT_TEST_FORMAT=sha256 puy test    # 同じテストを SHA-256 のリポジトリで
puy run tests/fuzz.pas -- --merges --packs --more --wider 1 20    # 乱数の操作列
```

テストには `git`(2.43.0 で確認)が要る。操作はすべて一時ディレクトリの中で行う。

PR と `main` への push のたびに `.github/workflows/ci.yml` が 3 つの OS でテストする。GitHub でリリースを公開すると、`release.yml` がテストと
ビルドを行い、zip をリリースに添付する。版の番号は `puy.toml` と `src/Pit/Misc.pas` の `PitVersion` の 2 か所にある。

| 文書 | 内容 |
| --- | --- |
| [REPORT.md](REPORT.md) | 対応範囲、既知の不一致、Puy の評価 |
| [FRICTION.md](FRICTION.md) | Puy の不具合、不足、書きにくさ(再現コード付き) |
| [DECISIONS.md](DECISIONS.md) | 実装の判断 |
| [BENCH.md](BENCH.md) | `git` との速度の比較 |
| [PROGRESS.md](PROGRESS.md) | 現在地と次の作業 |

## ライセンス

MIT([LICENSE](LICENSE))。リリースの zip には、実行ファイルに含まれる Puy のランタイムと第三者のソフトウェアのライセンスを
`THIRD-PARTY-LICENSES.txt` として入れてある。
