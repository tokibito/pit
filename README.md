# pit

Object Pascal([Puy](https://github.com/puy-lang/puy))だけで書いた、Git 互換のコマンドライン・ツール。
リポジトリの形式は Git と同じなので、同じリポジトリを `git` と `pit` で交互に操作できる。

目的は Puy の実用性の検証。結果は [REPORT.md](REPORT.md) にまとめた。

## 使い方

[Releases](https://github.com/tokibito/pit/releases) の zip(linux-x64、linux-arm64)を展開すると、`pit` をそのまま使える。
ソースからビルドするには次のようにする。

```
curl -fsSL https://github.com/puy-lang/puy/releases/download/v0.4.0/install.sh | PUY_VERSION=0.4.0 sh
export PATH="$HOME/.puy/bin:$PATH"
puy build
dist/linux-x64/pit init demo
```

引数は `git` と同じ。対応するコマンドと、対応しないものは REPORT.md にある。
`git` も含めて、ほかのコマンドは要らない(メッセージの編集だけは、`git` と同じく `sh` からエディターを呼ぶ)。
動作を確認したのは Linux だけ。

## 開発

```
puy fmt --check
puy build && puy test    # テストは dist/linux-x64/pit を動かし、git と結果を比べる
puy run tests/fuzz.pas -- --merges --packs --more --wider 1 20    # 乱数の操作列
```

テストには `git`(2.43.0 で確認)が要る。操作はすべて一時ディレクトリの中で行う。

GitHub でリリースを公開すると、`.github/workflows/release.yml` がテストとビルドを行い、zip をリリースに添付する。

| 文書 | 内容 |
| --- | --- |
| [REPORT.md](REPORT.md) | 対応範囲、既知の不一致、Puy の評価 |
| [FRICTION.md](FRICTION.md) | Puy の不具合、不足、書きにくさ(再現コード付き) |
| [DECISIONS.md](DECISIONS.md) | 実装の判断 |
| [BENCH.md](BENCH.md) | `git` との速度の比較 |
| [PROGRESS.md](PROGRESS.md) | 現在地と次の作業 |
