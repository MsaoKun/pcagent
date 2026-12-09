# Third-party notices

The experimental OAuth interoperability probe in internal/mcpprobe adapts the discovery, registration, redirect validation, PKCE and token exchange flow of [kuraneko1/gemini-desktop-commander-mcp](https://github.com/kuraneko1/gemini-desktop-commander-mcp/tree/c47a6a8496ab16252b587a8db16ce51964c2d896), specifically proxy/server.py. Changes include a Go port, local console consent instead of browser forms, resource/scope checks, bounded in-memory hashed state and rotating tokens. No Desktop Commander, Python proxy, or supergateway is included.

MIT License

Copyright (c) 2026 kuraneko1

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
