# PROGRESS

再開するときは最初にここを読む。

## 現在地

- [x] 1. init, hash-object, cat-file, write-tree, commit-tree
- [x] 2. add, status, commit, log, .gitignore, index v2
- [x] 3. diff(Myers), branch, switch, restore, tag, reflog
- [x] 4. 3-way merge、コンフリクト、cherry-pick, rebase(非対話)
- [x] 5. pack の読み書き(デルタ含む), gc, fsck
- [ ] 6. smart HTTP での clone, fetch, push
- [ ] 7. 性能

## 動かし方

```
curl -fsSL https://github.com/puy-lang/puy/releases/download/v0.3.0/install.sh | PUY_VERSION=0.3.0 sh
export PATH="$HOME/.puy/bin:$PATH"
puy build && puy test
```

テストは `dist/linux-x64/pit` を動かすので、先に `puy build` が要る(`PIT_BIN` で変えられる)。
