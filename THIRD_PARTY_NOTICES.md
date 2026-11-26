# 第三方开源组件声明（Third-Party Notices）

TermFlow（以下简称“本项目”）在开发与分发过程中使用了下述第三方开源软件。本文件列出各组件的版权归属、
许可证与用途，并在文末附上相应许可证全文。本项目对第三方代码的修改均已在“修改说明”一节中标注。

本项目自身代码版权归 TermFlow 项目作者所有；第三方组件版权归各自作者所有，均按原许可证条款使用。

---

## 一、组件清单

### 1. 直接依赖

| 组件 | 版本 | 许可证 | 用途 | 项目主页 |
| --- | --- | --- | --- | --- |
| SwiftTerm（含本项目定制扩展） | 1.99.2（vendored） | MIT | 终端模拟器（VT 解析、渲染、选区、链接识别） | https://github.com/migueldeicaza/SwiftTerm |
| Citadel | 0.12.1 | MIT | Swift SSH 客户端协议栈（会话、认证、SFTP） | https://github.com/orlandos-nl/Citadel |
| SwiftNIO | 2.104.0 | Apache-2.0 | 异步事件驱动网络框架 | https://github.com/apple/swift-nio |
| swift-nio-ssh | 0.3.7（Wellz26 fork） | Apache-2.0 | SSH 传输层协议实现 | https://github.com/apple/swift-nio-ssh |
| Swift Crypto | 3.15.1 | Apache-2.0 | 跨平台加密算法实现 | https://github.com/apple/swift-crypto |
| bcrypt_pbkdf / bcrypt / Blowfish（vendored） | OpenBSD 版本 | ISC（`blf.c` 为 BSD 4 条款） | OpenSSH 加密私钥的密钥派生与口令校验 | https://github.com/openbsd/src |
| RoyalVNCKit | main 分支（无 tag） | MIT | VNC/RFB 协议、认证与 macOS 帧缓冲渲染 | https://github.com/royalapplications/royalvnc |
| FreeRDP | 3.33.0（Homebrew bottle 精简运行时） | Apache-2.0 | RDP 协议客户端（内置 `sdl-freerdp`） | https://github.com/FreeRDP/FreeRDP |

### 2. 传递依赖（由上述依赖引入）

| 组件 | 版本 | 许可证 | 用途 | 项目主页 |
| --- | --- | --- | --- | --- |
| BigInt | 5.7.0 | MIT | 任意精度整数（Citadel 的大数运算） | https://github.com/attaswift/BigInt |
| swift-asn1 | 1.7.3 | Apache-2.0 | ASN.1 编解码 | https://github.com/apple/swift-asn1 |
| swift-atomics | 1.3.1 | Apache-2.0 | 原子操作原语 | https://github.com/apple/swift-atomics |
| swift-collections | 1.7.5 | Apache-2.0 | 常用数据结构 | https://github.com/apple/swift-collections |
| swift-log | 1.16.2 | Apache-2.0 | 日志 API | https://github.com/apple/swift-log |
| swift-system | 1.8.1 | Apache-2.0 | 系统调用封装 | https://github.com/apple/swift-system |
| FFmpeg（libavcodec/avformat/avfilter/avutil/swscale/swresample/avdevice） | 9.0.2 | LGPL-2.1 | H.264 等视频解码（FreeRDP 运行时依赖） | https://ffmpeg.org |
| x264 | r3222 | GPL-2.0 | H.264 编解码（FFmpeg 链接组件） | https://www.videolan.org/developers/x264.html |
| x265 | 4.3 | GPL-2.0 | HEVC 编解码（FFmpeg 链接组件） | https://www.videolan.org/developers/x265.html |
| SDL3 / SDL3_ttf | 3.4.20 / 3.2.2 | Zlib | 内置 FreeRDP 客户端的窗口、输入与文字渲染 | https://github.com/libsdl-org/SDL |
| OpenSSL | 4.1.0 | Apache-2.0 | TLS/加密原语（FreeRDP、FFmpeg 运行时依赖） | https://www.openssl.org |

> 本清单与 `Package.swift`、`Package.resolved` 及 `Vendor/` 目录保持一致；增删依赖时须同步更新本文件与
> 应用内「设置 › 关于 › 开源软件与致谢」。

---

## 二、MIT License

适用于：**SwiftTerm**、**Citadel**、**BigInt**。

各组件版权声明：

- SwiftTerm：Copyright (c) 2019-2026 Miguel de Icaza；Copyright (c) 2017-2019 The xterm.js authors；
  Copyright (c) 2014-2016 SourceLair Private Company；Copyright (c) 2012-2013 Christopher Jeffrey；
  Copyright (c) 2016 Ryan L McIntyre（Powerline Extra Symbols）。
- Citadel：Copyright (c) 2022 Orlandos。
- BigInt：Copyright (c) 2016-2017 Károly Lőrentey。

许可证正文：

```
Permission is hereby granted, free of charge, to any person obtaining
a copy of this software and associated documentation files (the
"Software"), to deal in the Software without restriction, including
without limitation the rights to use, copy, modify, merge, publish,
distribute, sublicense, and/or sell copies of the Software, and to
permit persons to whom the Software is furnished to do so, subject to
the following conditions:

The above copyright notice and this permission notice shall be
included in all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND,
EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF
MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND
NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE
LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION
OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION
WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
```

---

## 三、ISC License（OpenBSD）

适用于：`Sources/TermFlowCBcrypt/bcrypt.c`、`bcrypt-kdf.c` 及 OpenSSH `bcrypt_pbkdf` 派生实现。

版权声明：

```
Copyright (c) 2014 Ted Unangst <tedu@openbsd.org>
Copyright (c) 1997 Niels Provos <provos@umich.edu>
```

许可证正文：

```
Permission to use, copy, modify, and distribute this software for any
purpose with or without fee is hereby granted, provided that the above
copyright notice and this permission notice appear in all copies.

THE SOFTWARE IS PROVIDED "AS IS" AND THE AUTHOR DISCLAIMS ALL WARRANTIES
WITH REGARD TO THIS SOFTWARE INCLUDING ALL IMPLIED WARRANTIES OF
MERCHANTABILITY AND FITNESS. IN NO EVENT SHALL THE AUTHOR BE LIABLE FOR
ANY SPECIAL, DIRECT, INDIRECT, OR CONSEQUENTIAL DAMAGES OR ANY DAMAGES
WHATSOEVER RESULTING FROM LOSS OF USE, DATA OR PROFITS, WHETHER IN AN
ACTION OF CONTRACT, NEGLIGENCE OR OTHER TORTIOUS ACTION, ARISING OUT OF
OR IN CONNECTION WITH THE USE OR PERFORMANCE OF THIS SOFTWARE.
```

---

## 四、BSD 4-Clause License（Blowfish，`blf.c`）

适用于：`Sources/TermFlowCBcrypt/blf.c`（OpenBSD Blowfish 实现）。

```
Blowfish block cipher for OpenBSD
Copyright 1997 Niels Provos <provos@physnet.uni-hamburg.de>
All rights reserved.

Implementation advice by David Mazieres <dm@lcs.mit.edu>.

Redistribution and use in source and binary forms, with or without
modification, are permitted provided that the following conditions
are met:
1. Redistributions of source code must retain the above copyright
   notice, this list of conditions and the following disclaimer.
2. Redistributions in binary form must reproduce the above copyright
   notice, this list of conditions and the following disclaimer in the
   documentation and/or other materials provided with the distribution.
3. All advertising materials mentioning features or use of this software
   must display the following acknowledgement:
     This product includes software developed by Niels Provos.
4. The name of the author may not be used to endorse or promote products
   derived from this software without specific prior written permission.

THIS SOFTWARE IS PROVIDED BY THE AUTHOR ``AS IS'' AND ANY EXPRESS OR
IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED WARRANTIES
OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE DISCLAIMED.
IN NO EVENT SHALL THE AUTHOR BE LIABLE FOR ANY DIRECT, INDIRECT,
INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT
NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE,
DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY
THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
(INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE OF
THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
```

> 说明：本项目以源码形式内置该实现，随应用源码分发时附带本节声明即满足第 3 条署名要求。

---

## 五、Apache License 2.0

适用于：**SwiftNIO**、**swift-nio-ssh**、**Swift Crypto**、**swift-asn1**、**swift-atomics**、
**swift-collections**、**swift-log**、**swift-system**。

### 5.1 版权与 NOTICE

- SwiftNIO：Copyright 2017, 2018 The SwiftNIO Project。
- Swift Crypto：Copyright 2019 The SwiftCrypto Project。
- 其余组件：Copyright Apple Inc. 及各自贡献者。

SwiftNIO 的 NOTICE 文件另注明其包含/派生自以下作品（均为 MIT / Apache-2.0 / BSD-3-Clause）：
Netty（Apache-2.0）、Node.js llhttp（MIT）、uSHET `cpp_magic.h`（MIT）、FreeBSD `sha1.c`（BSD-3-Clause）、
Fabian Fett `Base64.swift`（Apache-2.0）、AsyncHTTPClient 片段（Apache-2.0）、SwiftCertificates 片段
（Apache-2.0）、Swift System 片段（Apache-2.0）、Swift Package Manager `TokenBucket.swift`（Apache-2.0）。

Swift Crypto 的 NOTICE 文件注明其包含 Google wycheproof 测试向量（Apache-2.0）及 SwiftNIO 派生代码
（Apache-2.0）。

### 5.2 许可证正文

```
                                 Apache License
                           Version 2.0, January 2004
                        http://www.apache.org/licenses/

   TERMS AND CONDITIONS FOR USE, REPRODUCTION, AND DISTRIBUTION

   1. Definitions.

      "License" shall mean the terms and conditions for use, reproduction,
      and distribution as defined by Sections 1 through 9 of this document.

      "Licensor" shall mean the copyright owner or entity authorized by
      the copyright owner that is granting the License.

      "Legal Entity" shall mean the union of the acting entity and all
      other entities that control, are controlled by, or are under common
      control with that entity. For the purposes of this definition,
      "control" means (i) the power, direct or indirect, to cause the
      direction or management of such entity, whether by contract or
      otherwise, or (ii) ownership of fifty percent (50%) or more of the
      outstanding shares, or (iii) beneficial ownership of such entity.

      "You" (or "Your") shall mean an individual or Legal Entity
      exercising permissions granted by this License.

      "Source" form shall mean the preferred form for making modifications,
      including but not limited to software source code, documentation
      source, and configuration files.

      "Object" form shall mean any form resulting from mechanical
      transformation or translation of a Source form, including but
      not limited to compiled object code, generated documentation,
      and conversions to other media types.

      "Work" shall mean the work of authorship, whether in Source or
      Object form, made available under the License, as indicated by a
      copyright notice that is included in or attached to the work
      (an example is provided in the Appendix below).

      "Derivative Works" shall mean any work, whether in Source or Object
      form, that is based on (or derived from) the Work and for which the
      editorial revisions, annotations, elaborations, or other modifications
      represent, as a whole, an original work of authorship. For the purposes
      of this License, Derivative Works shall not include works that remain
      separable from, or merely link (or bind by name) to the interfaces of,
      the Work and Derivative Works thereof.

      "Contribution" shall mean any work of authorship, including
      the original version of the Work and any modifications or additions
      to that Work or Derivative Works thereof, that is intentionally
      submitted to Licensor for inclusion in the Work by the copyright owner
      or by an individual or Legal Entity authorized to submit on behalf of
      the copyright owner. For the purposes of this definition, "submitted"
      means any form of electronic, verbal, or written communication sent
      to the Licensor or its representatives, including but not limited to
      communication on electronic mailing lists, source code control systems,
      and issue tracking systems that are managed by, or on behalf of, the
      Licensor for the purpose of discussing and improving the Work, but
      excluding communication that is conspicuously marked or otherwise
      designated in writing by the copyright owner as "Not a Contribution."

      "Contributor" shall mean Licensor and any individual or Legal Entity
      on behalf of whom a Contribution has been received by Licensor and
      subsequently incorporated within the Work.

   2. Grant of Copyright License. Subject to the terms and conditions of
      this License, each Contributor hereby grants to You a perpetual,
      worldwide, non-exclusive, no-charge, royalty-free, irrevocable
      copyright license to reproduce, prepare Derivative Works of,
      publicly display, publicly perform, sublicense, and distribute the
      Work and such Derivative Works in Source or Object form.

   3. Grant of Patent License. Subject to the terms and conditions of
      this License, each Contributor hereby grants to You a perpetual,
      worldwide, non-exclusive, no-charge, royalty-free, irrevocable
      (except as stated in this section) patent license to make, have made,
      use, offer to sell, sell, import, and otherwise transfer the Work,
      where such license applies only to those patent claims licensable
      by such Contributor that are necessarily infringed by their
      Contribution(s) alone or by combination of their Contribution(s)
      with the Work to which such Contribution(s) was submitted. If You
      institute patent litigation against any entity (including a
      cross-claim or counterclaim in a lawsuit) alleging that the Work
      or a Contribution incorporated within the Work constitutes direct
      or contributory patent infringement, then any patent licenses
      granted to You under this License for that Work shall terminate
      as of the date such litigation is filed.

   4. Redistribution. You may reproduce and distribute copies of the
      Work or Derivative Works thereof in any medium, with or without
      modifications, and in Source or Object form, provided that You
      meet the following conditions:

      (a) You must give any other recipients of the Work or
          Derivative Works a copy of this License; and

      (b) You must cause any modified files to carry prominent notices
          stating that You changed the files; and

      (c) You must retain, in the Source form of any Derivative Works
          that You distribute, all copyright, patent, trademark, and
          attribution notices from the Source form of the Work,
          excluding those notices that do not pertain to any part of
          the Derivative Works; and

      (d) If the Work includes a "NOTICE" text file as part of its
          distribution, then any Derivative Works that You distribute must
          include a readable copy of the attribution notices contained
          within such NOTICE file, excluding those notices that do not
          pertain to any part of the Derivative Works, in at least one
          of the following places: within a NOTICE text file distributed
          as part of the Derivative Works; within the Source form or
          documentation, if provided along with the Derivative Works; or,
          within a display generated by the Derivative Works, if and
          wherever such third-party notices normally appear. The contents
          of the NOTICE file are for informational purposes only and
          do not modify the License. You may add Your own attribution
          notices within Derivative Works that You distribute, alongside
          or as an addendum to the NOTICE text from the Work, provided
          that such additional attribution notices cannot be construed
          as modifying the License.

      You may add Your own copyright statement to Your modifications and
      may provide additional or different license terms and conditions
      for use, reproduction, or distribution of Your modifications, or
      for any such Derivative Works as a whole, provided Your use,
      reproduction, and distribution of the Work otherwise complies with
      the conditions stated in this License.

   5. Submission of Contributions. Unless You explicitly state otherwise,
      any Contribution intentionally submitted for inclusion in the Work
      by You to the Licensor shall be under the terms and conditions of
      this License, without any additional terms or conditions.
      Notwithstanding the above, nothing herein shall supersede or modify
      the terms of any separate license agreement you may have executed
      with Licensor regarding such Contributions.

   6. Trademarks. This License does not grant permission to use the trade
      names, trademarks, service marks, or product names of the Licensor,
      except as required for reasonable and customary use in describing the
      origin of the Work and reproducing the content of the NOTICE file.

   7. Disclaimer of Warranty. Unless required by applicable law or
      agreed to in writing, Licensor provides the Work (and each
      Contributor provides its Contributions) on an "AS IS" BASIS,
      WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or
      implied, including, without limitation, any warranties or conditions
      of TITLE, NON-INFRINGEMENT, MERCHANTABILITY, or FITNESS FOR A
      PARTICULAR PURPOSE. You are solely responsible for determining the
      appropriateness of using or redistributing the Work and assume any
      risks associated with Your exercise of permissions under this License.

   8. Limitation of Liability. In no event and under no legal theory,
      whether in tort (including negligence), contract, or otherwise,
      unless required by applicable law (such as deliberate and grossly
      negligent acts) or agreed to in writing, shall any Contributor be
      liable to You for damages, including any direct, indirect, special,
      incidental, or consequential damages of any character arising as a
      result of this License or out of the use or inability to use the
      Work (including but not limited to damages for loss of goodwill,
      work stoppage, computer failure or malfunction, or any and all
      other commercial damages or losses), even if such Contributor
      has been advised of the possibility of such damages.

   9. Accepting Warranty or Additional Liability. While redistributing
      the Work or Derivative Works thereof, You may choose to offer,
      and charge a fee for, acceptance of support, warranty, indemnity,
      or other liability obligations and/or rights consistent with this
      License. However, in accepting such obligations, You may act only
      on Your own behalf and on Your sole responsibility, not on behalf
      of any other Contributor, and only if You agree to indemnify,
      defend, and hold each Contributor harmless for any liability
      incurred by, or claims asserted against, such Contributor by reason
      of your accepting any such warranty or additional liability.

   END OF TERMS AND CONDITIONS

   APPENDIX: How to apply the Apache License to your work.

      To apply the Apache License to your work, attach the following
      boilerplate notice, with the fields enclosed by brackets "[]"
      replaced with your own identifying information. (Don't include
      the brackets!)  The text should be enclosed in the appropriate
      comment syntax for the file format. We also recommend that a
      file or class name and description of purpose be included on the
      same "printed page" as the copyright notice for easier
      identification within third-party archives.

   Copyright [yyyy] [name of copyright owner]

   Licensed under the Apache License, Version 2.0 (the "License");
   you may not use this file except in compliance with the License.
   You may obtain a copy of the License at

       http://www.apache.org/licenses/LICENSE-2.0

   Unless required by applicable law or agreed to in writing, software
   distributed under the License is distributed on an "AS IS" BASIS,
   WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
   See the License for the specific language governing permissions and
   limitations under the License.
```

---

## 六、内置运行时说明（FreeRDP）

TermFlow 的 RDP 会话由内置的 `sdl-freerdp`（`Contents/Resources/freerdp/`）提供，其组成如下：

- **FreeRDP 3.33.0**：Apache-2.0。二进制取自 Homebrew bottle，未修改源代码，
  仅用 `install_name_tool` 将动态库依赖重写为 `@loader_path` 以实现应用内自包含。
- **FFmpeg 9.0.2**：LGPL-2.1。以动态库形式随包分发，未修改源码；用户可用兼容版本替换
  `Contents/Resources/freerdp/lib/` 下的同名动态库。
- **x264 / x265**：GPL-2.0。作为 FFmpeg 的链接组件随包分发。
- 其余依赖（SDL3、OpenSSL、FreeType、HarfBuzz、libpng、jansson、libusb、libfido2 等）
  均为各自原许可证，同样未修改源码。

> 合规提示：内置运行时包含 **GPL-2.0** 组件（x264、x265）。若对外分发本项目，需同时满足
> GPL-2.0 的源码提供义务；仅内部使用时不受此约束。如需完全规避 GPL，可改为不内置
> 或改用自行编译的 `-DWITH_FFMPEG=OFF` 版本。

---

## 七、修改说明（本项目对第三方代码的改动）

1. **SwiftTerm**（`Vendor/SwiftTerm`）
   - 基于 SwiftTerm 1.99.2 定制：新增语义高亮渲染扩展（`TerminalSemanticHighlighting` 等钩子），
     用于在不修改终端缓冲区的前提下按需着色，详见 `Vendor/SwiftTerm/README.md`。
   - 构建接入方式改为 SwiftPM target + 构建信息插件；未改变终端模拟核心行为。
2. **bcrypt_pbkdf / bcrypt / Blowfish**（`Sources/TermFlowCBcrypt`）
   - 由 OpenBSD 源码内置；为与 Citadel 自带的同名符号隔离，导出符号统一加 `xt_` 前缀
     （见 `xt_kdf_shim.c`），算法实现未改动。
3. 其余依赖均以 Swift Package Manager 原样引用，未修改源码。

---

*本文件随 TermFlow 应用分发（应用包内 `Contents/Resources/THIRD_PARTY_NOTICES.md`）。
如发现遗漏或错误，请通过项目仓库反馈。*