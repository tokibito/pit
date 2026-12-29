# PROGRESS

再開するときは最初にここを読む。

## 現在地

- [x] 1. init, hash-object, cat-file, write-tree, commit-tree
- [x] 2. add, status, commit, log, .gitignore, index v2
- [x] 3. diff(Myers), branch, switch, restore, tag, reflog
- [x] 4. 3-way merge、コンフリクト、cherry-pick, rebase(非対話)
- [x] 5. pack の読み書き(デルタ含む), gc, fsck
- [x] 6. smart HTTP での clone, fetch, push
- [x] 7. 性能
- [x] 差分テストの操作を増やす(`--merges`、`--packs`、`--more`、`--wider`)
- [x] REPORT.md
- [x] 8. SHA-256、Windows と macOS、3 つの OS の CI
- [x] 9. ssh、認証情報、浅い clone、部分 clone、バンドル、サーバー側
- [x] 10. stash、clean、rebase -i、add -p、bisect、rerere、octopus
- [x] 11. log --graph と -S / -L / --follow、blame、grep、diff の残り
- [x] 12. フック、属性、署名、archive
- [x] 13. apply、am、format-patch、describe、notes、range-diff、fast-export / fast-import
- [x] 14. worktree、submodule、reftable、sparse-checkout、commit-graph、multi-pack-index

全体のまとめは `REPORT.md`、判断は `DECISIONS.md`、Puy で困った点は `FRICTION.md`。

## 動かし方

```
curl -fsSL https://github.com/puy-lang/puy/releases/download/v0.4.0/install.sh | PUY_VERSION=0.4.0 sh
export PATH="$HOME/.puy/bin:$PATH"
puy build && puy test
```

テストは `dist/linux-x64/pit` を動かすので、先に `puy build` が要る(`PIT_BIN` で変えられる)。
4 コアで約 8 分かかる。

不一致を探す手順:

1. `puy build tests/fuzz.pas -o fuzz` で作り、`./fuzz --merges --packs --more --wider 最初 最後` を範囲を分けて
   並列に動かす。1 シードは 1 〜 3 秒。失敗すると、最後のコマンドと、そこまでの操作列が出る。
2. `PIT_KEEP=1 TMPDIR=ディレクトリ ./fuzz ... シード` で、失敗したときのリポジトリを残す(`g` が `git`、`p` が `pit`)。
3. `git` の挙動を小さなリポジトリで確かめ、直す。シードは `tests/Pit/Fuzz_test.pas`、操作を絞ったものは
   ほかの `*_test.pas` に足す。

SHA-256 で動かすには `PIT_TEST_FORMAT=sha256`、reftable で動かすには新しい `git` を PATH に置いて `PIT_TEST_REFS=reftable` を付ける。

CI の記録は `gh run view --log` で見る。Windows と macOS だけで失敗したときは、まず `sed -i` など道具の違いを疑う(`Harness.SedInPlace`)。

既存の生成の順番を変えると、これまでのシードの意味が変わる。新しい操作は `TFuzzOptions` に項目を足して加える。

`tests/diffcheck.pas` は差分のハンクだけを `git diff` と比べる。`bench/make_history.pas` は性能測定用の
履歴を作る(`BENCH.md`)。

## 次の作業

- 性能: 大きな履歴を読む操作と clone(`BENCH.md`)。起動時間は Puy の側の問題(F-23)。
- 対応しないもの(`REPORT.md`)のうち要るもの: ビットマップ、dumb HTTP、`--bundle-uri`、`daemon`。
- GitHub への push と、非公開リポジトリの clone を実際に試す(認証の流れは手元のサーバーでだけ確かめた)。
- arm64 の Linux と Windows で動かす。CI は Linux と Windows が x64、macOS が arm64 だけ。

## 未解決

- シード 1227(`--merges --packs --more`)。種類の違うファイルの衝突とリネームが重なると、リネーム先の選び方が
  `git` と違う。原因は調べきれていない。
- `diff --stat` や `--numstat` の行数だけが違うシード(3329、6149 など)は、`git` が最短でない差分を出す場合で、
  直す対象にしていない(`DECISIONS.md` D-11)。
- 同じ長さの差分が複数あるとき、ハンクの位置が `git` と違うことがある(`REPORT.md`「既知の不一致」)。
