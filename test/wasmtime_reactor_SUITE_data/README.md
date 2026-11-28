# Reactor binaries

Built by erlang_wasm from `test/fixtures/lang` (the same sources), with
wasi-sdk 34 on arm64 macOS, so both runtimes are tested with the same guests.
Rebuild with `scripts/build-quickjs-reactor.sh` and
`scripts/build-lua-reactor.sh`, and copy the result here.

- `qjs_reactor.wasm`: [quickjs-ng](https://github.com/quickjs-ng/quickjs)
  0.16.2. Copyright (c) 2017-2026 Fabrice Bellard, 2017-2024 Charlie Gordon,
  2023-2026 Ben Noordhuis and 2023-2026 Saúl Ibarra Corretgé. MIT License.
- `lua_reactor.wasm`: [Lua](https://www.lua.org) 5.4.9. Copyright (c)
  1994-2026 Lua.org, PUC-Rio. MIT License.

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
