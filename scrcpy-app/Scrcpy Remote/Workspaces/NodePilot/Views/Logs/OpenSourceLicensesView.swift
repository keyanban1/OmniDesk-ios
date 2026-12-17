import SwiftUI

struct OpenSourceLibrary: Identifiable {
    let id = UUID()
    let name: String
    let licenseName: String
    let copyright: String
    let url: String
    let summary: String
    let licenseText: String
}

struct OpenSourceLicensesView: View {
    @Environment(\.openURL) private var openURL

    private let libraries: [OpenSourceLibrary] = [
        OpenSourceLibrary(
            name: "Tailscale (tsnet)",
            licenseName: "BSD-3-Clause",
            copyright: "Copyright (c) Tailscale Inc & AUTHORS",
            url: "https://github.com/tailscale/tailscale",
            summary: "嵌入式用户态 Tailscale 组网与 WireGuard 隧道核心。",
            licenseText: """
Redistribution and use in source and binary forms, with or without modification, are permitted provided that the following conditions are met:

1. Redistributions of source code must retain the above copyright notice, this list of conditions and the following disclaimer.
2. Redistributions in binary form must reproduce the above copyright notice, this list of conditions and the following disclaimer in the documentation and/or other materials provided with the distribution.
3. Neither the name of the copyright holder nor the names of its contributors may be used to endorse or promote products derived from this software without specific prior written permission.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS" AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE DISCLAIMED.
"""
        ),
        OpenSourceLibrary(
            name: "noVNC",
            licenseName: "MPL-2.0",
            copyright: "Copyright (c) The noVNC Authors",
            url: "https://github.com/novnc/noVNC",
            summary: "离线内嵌 HTML5 VNC 客户端，用于虚拟机远程图形桌面控制台。",
            licenseText: """
This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0. If a copy of the MPL was not distributed with this file, You can obtain one at https://mozilla.org/MPL/2.0/.

Software distributed under the License is distributed on an "AS IS" basis, WITHOUT WARRANTY OF ANY KIND, either express or implied.
"""
        ),
        OpenSourceLibrary(
            name: "xterm.js & @xterm/addon-fit",
            licenseName: "MIT",
            copyright: "Copyright (c) The xterm.js Authors",
            url: "https://github.com/xtermjs/xterm.js",
            summary: "离线内嵌终端模拟器，用于 LXC 容器、串口与节点 Shell 控制台。",
            licenseText: """
Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT.
"""
        ),
        OpenSourceLibrary(
            name: "gorilla/websocket",
            licenseName: "BSD-2-Clause",
            copyright: "Copyright (c) The Gorilla WebSocket Authors",
            url: "https://github.com/gorilla/websocket",
            summary: "Go 语言高性能 WebSocket 实现，用于代理 Proxmox 控制台流。",
            licenseText: """
Redistribution and use in source and binary forms, with or without modification, are permitted provided that the following conditions are met:

1. Redistributions of source code must retain the above copyright notice, this list of conditions and the following disclaimer.
2. Redistributions in binary form must reproduce the above copyright notice, this list of conditions and the following disclaimer in the documentation and/or other materials provided with the distribution.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS" AND ANY EXPRESS OR IMPLIED WARRANTIES ARE DISCLAIMED.
"""
        )
    ]

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("NodePilot 致谢以下优秀开源项目")
                        .font(.headline)
                    Text("NodePilot 是一款独立的第三方虚拟化集群管理工具，与 Proxmox Server Solutions GmbH 及 Tailscale Inc. 无隶属关系。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .pveCard()

                ForEach(libraries) { lib in
                    NavigationLink {
                        licenseDetailView(lib)
                    } label: {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 8) {
                                    Text(lib.name)
                                        .font(.subheadline.bold())
                                        .foregroundStyle(.primary)
                                    Text(lib.licenseName)
                                        .font(.caption2.bold())
                                        .foregroundStyle(Color.accentColor)
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 2)
                                        .background(Color.accentColor.opacity(0.14), in: Capsule())
                                }
                                Text(lib.summary)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Text(lib.copyright)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .pveCard(padding: 14, cornerRadius: 16)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(16)
        }
        .background(AppTheme.canvas.ignoresSafeArea())
        .navigationTitle("开源许可")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func licenseDetailView(_ lib: OpenSourceLibrary) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(lib.name)
                        .font(.title3.bold())
                    Text("\(lib.licenseName) · \(lib.copyright)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if let url = URL(string: lib.url) {
                        Button {
                            openURL(url)
                        } label: {
                            Label(lib.url, systemImage: "safari")
                                .font(.caption)
                        }
                        .padding(.top, 2)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .pveCard()

                Text(lib.licenseText)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .pveCard()
            }
            .padding(16)
        }
        .background(AppTheme.canvas.ignoresSafeArea())
        .navigationTitle(lib.name)
        .navigationBarTitleDisplayMode(.inline)
    }
}
