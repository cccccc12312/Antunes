import SwiftUI

struct PlayerBottomActionsSettingsView: View {
    @EnvironmentObject private var settings: SettingsManager

    private var actions: [PlayerBottomAction] { settings.playerBottomActions }

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $settings.playerBottomLiquidButtons) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("液态按钮")
                        Text("关闭后回到之前的扁平化背景")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .accessibilityIdentifier("playerBottomLiquidButtonsToggle")
            }

            Section {
                ForEach(Array(actions.enumerated()), id: \.element) { index, action in
                    HStack(spacing: 12) {
                        Image(systemName: action.systemImage)
                            .foregroundStyle(Theme.accent)
                            .frame(width: 24)
                        Text(action.title)
                        Spacer(minLength: 8)
                        HStack(spacing: 4) {
                            Button {
                                move(action, offset: -1)
                            } label: {
                                Image(systemName: "chevron.up")
                                    .frame(width: 32, height: 32)
                            }
                            .buttonStyle(.borderless)
                            .disabled(index == 0)
                            .accessibilityLabel("上移 \(action.title)")

                            Button {
                                move(action, offset: 1)
                            } label: {
                                Image(systemName: "chevron.down")
                                    .frame(width: 32, height: 32)
                            }
                            .buttonStyle(.borderless)
                            .disabled(index == actions.count - 1)
                            .accessibilityLabel("下移 \(action.title)")

                            Button(role: .destructive) {
                                remove(action)
                            } label: {
                                Image(systemName: "xmark")
                                    .frame(width: 32, height: 32)
                            }
                            .buttonStyle(.borderless)
                            .disabled(actions.count <= PlayerBottomAction.minimumCount)
                            .accessibilityLabel("移除 \(action.title)")
                        }
                    }
                }
            } header: {
                Text("已显示 \(actions.count)/\(PlayerBottomAction.maximumCount)")
            } footer: {
                Text("选择 2–5 个按钮显示在播放页底部，排列顺序就是底部从左到右的顺序。")
            }

            Section("可添加") {
                let available = PlayerBottomAction.allCases.filter { !actions.contains($0) }
                if available.isEmpty {
                    Text("所有功能都已显示在底部")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(available) { action in
                        Button {
                            add(action)
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: action.systemImage)
                                    .foregroundStyle(Theme.accent)
                                    .frame(width: 24)
                                Text(action.title)
                                Spacer()
                                Image(systemName: "plus.circle.fill")
                                    .foregroundStyle(Theme.accent)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(actions.count >= PlayerBottomAction.maximumCount)
                        .accessibilityLabel("添加 \(action.title)")
                    }
                }
            }
        }
        .accessibilityIdentifier("playerBottomActionsSettings")
        .navigationTitle("底部常用功能")
        #if os(iOS)
        .modifier(AppToggleStyleModifier())
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }

    private func move(_ action: PlayerBottomAction, offset: Int) {
        var list = settings.playerBottomActions
        guard let index = list.firstIndex(of: action) else { return }
        let target = index + offset
        guard list.indices.contains(target) else { return }
        list.swapAt(index, target)
        settings.playerBottomActions = list
    }

    private func add(_ action: PlayerBottomAction) {
        var list = settings.playerBottomActions
        guard !list.contains(action), list.count < PlayerBottomAction.maximumCount else { return }
        list.append(action)
        settings.playerBottomActions = list
    }

    private func remove(_ action: PlayerBottomAction) {
        var list = settings.playerBottomActions
        guard list.count > PlayerBottomAction.minimumCount else { return }
        list.removeAll { $0 == action }
        settings.playerBottomActions = list
    }
}
