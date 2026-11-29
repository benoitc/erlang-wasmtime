# wasi:nn fixtures

From erlang_wasm (commit 97fec9e), so both runtimes run the same guests:
`wasinn` and `nncommand` are its `test/fixtures/component/<name>`, built by
its `scripts/build-component-fixture.sh`; `wasi-nn.wit` is the upstream
interface they were built from.
