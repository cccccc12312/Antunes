#if os(iOS)
import SwiftUI
import UIKit

struct PlaylistSearchField: View {
    @Binding var text: String
    @Binding var isFocused: Bool
    var placeholder = String(localized: "搜索歌单内歌曲", bundle: AppLanguage.bundle)
    var hint = String(localized: "按歌名、歌手或专辑搜索", bundle: AppLanguage.bundle)
    var identifier = "likedSongsSearch"
    @AppStorage("customGlass") private var customGlass = false

    var body: some View {
        let localizedPlaceholder = L(placeholder)
        let localizedHint = L(hint)
        if customGlass {
            AnyuSearchField(text: $text, placeholder: localizedPlaceholder, externalFocus: $isFocused)
                .accessibilityHint(localizedHint)
                .accessibilityIdentifier(identifier)
        } else {
            SystemPlaylistSearchField(text: $text, isFocused: $isFocused, placeholder: localizedPlaceholder,
                                      hint: localizedHint, identifier: identifier)
        }
    }
}

private struct AnyuSearchField: View {
    @Binding var text: String
    let placeholder: String
    var externalFocus: Binding<Bool>?
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField(placeholder, text: $text)
                .textFieldStyle(.plain)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .submitLabel(.search)
                .focused($focused)
                .onAppear { focused = externalFocus?.wrappedValue ?? false }
                .onChange(of: externalFocus?.wrappedValue) { value in
                    if let value { focused = value }
                }
                .onChange(of: focused) { externalFocus?.wrappedValue = $0 }
            if !text.isEmpty {
                Button { text = ""; focused = true } label: {
                    Image(systemName: "xmark").font(.caption.bold())
                        .frame(width: 26, height: 26)
                        .background { AnyuGlassSurface(shape: Circle()) }
                        .frame(width: 40, height: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清空搜索")
            }
        }
        .padding(.leading, 16)
        .padding(.trailing, 5)
        .frame(minHeight: 44)
        .background { AnyuGlassSurface(shape: Capsule()) }
    }
}

private struct AppSearchField: ViewModifier {
    @Binding var text: String
    let placeholder: String
    var autoFocus: Bool = false
    @AppStorage("customGlass") private var customGlass = false
    @ObservedObject private var settings = SettingsManager.shared
    @State private var editing = false
    @State private var searchPresented = false
    @State private var focusTask: Task<Void, Never>?

    private func consumeFocusRequestIfNeeded(present: @escaping () -> Void) {
        guard autoFocus, text.isEmpty, let request = settings.consumeSearchFocusRequest() else { return }
        focusTask?.cancel()
        focusTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard !Task.isCancelled, settings.isCurrentSearchFocus(request), text.isEmpty else { return }
            present()
        }
    }

    func body(content: Content) -> some View {
        if !customGlass {
            if #available(iOS 17.0, *) {
                content
                    .searchable(text: $text, isPresented: $searchPresented, placement: .navigationBarDrawer(displayMode: .always), prompt: Text(LocalizedStringKey(placeholder)))
                    .onAppear {
                        consumeFocusRequestIfNeeded { searchPresented = true }
                    }
                    .onDisappear { focusTask?.cancel() }
                    .onChange(of: settings.searchFocusRequestID) { _ in
                        consumeFocusRequestIfNeeded { searchPresented = true }
                    }
            } else {
                content.searchable(text: $text, placement: .navigationBarDrawer(displayMode: .always), prompt: Text(LocalizedStringKey(placeholder)))
            }
        } else {
            content.safeAreaInset(edge: .top, spacing: 0) {
                HStack(spacing: 8) {
                    AnyuSearchField(text: $text, placeholder: placeholder, externalFocus: $editing)
                    if editing {
                        Button("取消") { editing = false; text = "" }
                            .buttonStyle(.plain)
                            .padding(.horizontal, 12).frame(height: 44)
                            .background { AnyuGlassSurface(shape: Capsule()) }
                    }
                }
                .padding(.horizontal, 16).padding(.vertical, 6)
            }
            .onAppear {
                consumeFocusRequestIfNeeded { editing = true }
            }
            .onDisappear { focusTask?.cancel() }
            .onChange(of: settings.searchFocusRequestID) { _ in
                consumeFocusRequestIfNeeded { editing = true }
            }
        }
    }
}

extension View {
    func appSearchable(text: Binding<String>, prompt: String, autoFocus: Bool = false) -> some View {
        modifier(AppSearchField(text: text, placeholder: prompt, autoFocus: autoFocus))
    }
}

struct AppInlineSearch: View {
    let placeholder: String
    @Binding var text: String
    @AppStorage("customGlass") private var customGlass = false

    var body: some View {
        if customGlass {
            AnyuSearchField(text: $text, placeholder: placeholder)
        } else {
            TextField(LocalizedStringKey(placeholder), text: $text).textFieldStyle(.roundedBorder)
        }
    }
}

struct GlassToolbarItem<Label: View>: ToolbarContent {
    var placement: ToolbarItemPlacement = .topBarTrailing
    @ViewBuilder var label: () -> Label
    @AppStorage("customGlass") private var customGlass = false

    var body: some ToolbarContent {
        if #available(iOS 26.0, *), customGlass {
            ToolbarItem(placement: placement) {
                label().frame(width: 44, height: 44)
                    .background { AnyuGlassSurface(shape: Circle()) }
            }
            .sharedBackgroundVisibility(.hidden)
        } else {
            ToolbarItem(placement: placement) {
                if customGlass {
                    label().frame(width: 40, height: 40)
                        .background { AnyuGlassSurface(shape: Circle()) }
                } else {
                    label()
                }
            }
        }
    }
}

private struct SystemPlaylistSearchField: UIViewRepresentable {
    @Binding var text: String
    @Binding var isFocused: Bool
    var placeholder = String(localized: "搜索歌单内歌曲", bundle: AppLanguage.bundle)
    var hint = String(localized: "按歌名、歌手或专辑搜索", bundle: AppLanguage.bundle)
    var identifier = "likedSongsSearch"

    func makeUIView(context: Context) -> UISearchBar {
        let bar = UISearchBar()
        bar.searchBarStyle = .minimal
        bar.placeholder = placeholder
        bar.searchTextField.accessibilityHint = hint
        bar.searchTextField.accessibilityIdentifier = identifier
        bar.autocapitalizationType = .none
        bar.autocorrectionType = .no
        bar.delegate = context.coordinator
        return bar
    }

    func updateUIView(_ bar: UISearchBar, context: Context) {
        context.coordinator.parent = self
        // Marked text belongs to the input method until the user commits it.
        if bar.searchTextField.markedTextRange == nil, bar.text != text {
            bar.text = text
        }
        if isFocused && !bar.searchTextField.isFirstResponder {
            // A newly revealed field joins the window after this update.
            DispatchQueue.main.async { [weak bar, weak coordinator = context.coordinator] in
                guard bar?.window != nil, coordinator?.parent.isFocused == true else { return }
                bar?.searchTextField.becomeFirstResponder()
            }
        } else if !isFocused && bar.searchTextField.isFirstResponder {
            bar.searchTextField.resignFirstResponder()
        }
    }

    static func dismantleUIView(_ bar: UISearchBar, coordinator: Coordinator) {
        bar.delegate = nil
        bar.searchTextField.resignFirstResponder()
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UISearchBarDelegate {
        var parent: SystemPlaylistSearchField

        init(_ parent: SystemPlaylistSearchField) { self.parent = parent }

        func searchBar(_ searchBar: UISearchBar, textDidChange searchText: String) {
            guard searchBar.searchTextField.markedTextRange == nil else { return }
            parent.text = searchText
        }

        func searchBarTextDidBeginEditing(_ searchBar: UISearchBar) {
            parent.isFocused = true
        }

        func searchBarTextDidEndEditing(_ searchBar: UISearchBar) {
            parent.isFocused = false
        }

        func searchBarSearchButtonClicked(_ searchBar: UISearchBar) {
            searchBar.searchTextField.resignFirstResponder()
        }
    }
}
#endif
