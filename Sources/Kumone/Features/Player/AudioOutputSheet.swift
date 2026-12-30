#if os(iOS)
import SwiftUI

/// 「音频输出」弹窗：系统输出 / AirPlay + DLNA 音箱发现、连接与手动添加 IP。
struct AudioOutputSheet: View {
    @ObservedObject private var dlna = DLNACastService.shared
    @Environment(\.dismiss) private var dismiss
    @State private var airPlayRequest = 0
    @State private var manualIP = ""

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    systemOutputCard
                    dlnaSection
                    manualAddSection
                }
                .padding(.horizontal, 18)
                .padding(.top, 8)
                .padding(.bottom, 28)
            }
            .navigationTitle("音频输出")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                        .tint(Theme.accent)
                }
            }
            .background {
                RoutePickerButton(
                    diameter: 1, glyphSize: 1, request: airPlayRequest,
                    tint: .clear, background: .clear
                )
                .opacity(0.01)
                .allowsHitTesting(false)
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .modifier(ReadableGlassSheet())
        .onAppear { dlna.startScan() }
        .onDisappear { dlna.stopScan() }
    }

    private var systemOutputCard: some View {
        Button {
            if dlna.isCasting {
                dlna.disconnect()
            } else {
                airPlayRequest += 1
            }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "airplayaudio")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(Theme.accent)
                    .frame(width: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text("系统输出 / AirPlay")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(dlna.isCasting ? .primary : Theme.accent)
                    Text("本机扬声器、蓝牙、AirPlay 设备")
                        .font(.caption)
                        .foregroundStyle(dlna.isCasting ? AnyShapeStyle(.secondary) : AnyShapeStyle(Theme.accent.opacity(0.8)))
                }
                Spacer()
                if !dlna.isCasting {
                    Image(systemName: "checkmark")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.accent)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .background(.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private var dlnaSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("DLNA")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    dlna.startScan()
                } label: {
                    if dlna.isScanning {
                        ProgressView()
                            .controlSize(.small)
                            .tint(Theme.accent)
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Theme.accent)
                    }
                }
                .disabled(dlna.isScanning)
                .accessibilityLabel("刷新 DLNA 设备")
            }
            .padding(.horizontal, 4)

            VStack(spacing: 0) {
                if dlna.devices.isEmpty {
                    HStack(spacing: 10) {
                        Image(systemName: "hifispeaker")
                            .font(.system(size: 16))
                            .foregroundStyle(.secondary)
                            .frame(width: 26)
                        Text(dlna.isScanning ? "正在搜索局域网内的 DLNA 音箱…" : "未发现 DLNA 音箱，可刷新或下方手动添加 IP")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 14)
                } else {
                    ForEach(Array(dlna.devices.enumerated()), id: \.element.id) { index, device in
                        let isConnected = dlna.connectedDevice?.id == device.id
                        let isConnecting = dlna.isConnectingID == device.id
                        Button {
                            dlna.toggleDevice(device)
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "hifispeaker")
                                    .font(.system(size: 18, weight: .medium))
                                    .foregroundStyle(isConnected ? Theme.accent : .primary)
                                    .frame(width: 28)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(device.name)
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(isConnected ? Theme.accent : .primary)
                                        .lineLimit(1)
                                    Text(device.host)
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                if isConnecting {
                                    ProgressView().controlSize(.small)
                                } else if isConnected {
                                    Image(systemName: "checkmark")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(Theme.accent)
                                }
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 13)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            if device.isManual {
                                Button(role: .destructive) {
                                    dlna.removeManualDevice(device)
                                } label: {
                                    Label("移除手动设备", systemImage: "trash")
                                }
                            }
                        }
                        if index + 1 < dlna.devices.count {
                            Divider().padding(.leading, 56)
                        }
                    }
                }
            }
            .background(.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 16, style: .continuous))

            if let message = dlna.statusMessage {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(Theme.accent)
                    .padding(.horizontal, 4)
            }

            Text("小爱音箱需先在小爱音箱 App 里打开「DLNA 音乐播放」，并与手机同一 Wi-Fi。投送期间手机静音续播，歌词与进度照常；再点一次已连接的音箱可切回本机。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 4)
        }
    }

    private var manualAddSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("手动添加")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 4)

            HStack(spacing: 10) {
                TextField("音箱 IP，例如 192.168.1.108", text: $manualIP)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                    .keyboardType(.URL)
                    .font(.subheadline)
                    .submitLabel(.done)
                    .onSubmit { addManual() }

                Button {
                    addManual()
                } label: {
                    if dlna.isAddingManual {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("添加")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(manualIP.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? .secondary : Theme.accent)
                    }
                }
                .disabled(dlna.isAddingManual || manualIP.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 13)
            .background(.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
    }

    private func addManual() {
        let target = manualIP
        Task {
            if await dlna.addManualDevice(input: target) {
                manualIP = ""
            }
        }
    }
}
#endif
