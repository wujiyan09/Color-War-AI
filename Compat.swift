import SwiftUI
import UIKit
import PhotosUI
import UniformTypeIdentifiers

// MARK: - iOS 15 兼容层
// 新系统（iOS 26 / 18 / 17 / 16）上调用原生 API，外观与行为保持不变；
// 旧系统退回到最接近的替代实现。

// MARK: Liquid Glass

struct CWGlass {
    var tintColor: Color? = nil
    var isInteractive = false

    static var regular: CWGlass { CWGlass() }

    func tint(_ color: Color?) -> CWGlass {
        var copy = self
        copy.tintColor = color
        return copy
    }

    func interactive(_ enabled: Bool = true) -> CWGlass {
        var copy = self
        copy.isInteractive = enabled
        return copy
    }

    @available(iOS 26.0, *)
    var native: Glass {
        var glass = Glass.regular
        if let tintColor { glass = glass.tint(tintColor) }
        if isInteractive { glass = glass.interactive() }
        return glass
    }
}

enum CWGlassShape {
    case rect(cornerRadius: CGFloat)
    case capsule
    case circle
}

private struct CWGlassModifier: ViewModifier {
    let glass: CWGlass
    let shape: CWGlassShape

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            switch shape {
            case .rect(let radius):
                content.glassEffect(glass.native, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            case .capsule:
                content.glassEffect(glass.native, in: Capsule())
            case .circle:
                content.glassEffect(glass.native, in: Circle())
            }
        } else {
            switch shape {
            case .rect(let radius):
                fallback(content, RoundedRectangle(cornerRadius: radius, style: .continuous))
            case .capsule:
                fallback(content, Capsule())
            case .circle:
                fallback(content, Circle())
            }
        }
    }

    private func fallback<S: InsettableShape>(_ content: Content, _ s: S) -> some View {
        content
            .background((glass.tintColor ?? .clear).opacity(0.85), in: s)
            .background(.ultraThinMaterial, in: s)
            .overlay(s.strokeBorder(Color.white.opacity(0.22), lineWidth: 0.6))
    }
}

extension View {
    func cwGlass(_ glass: CWGlass = .regular, in shape: CWGlassShape = .capsule) -> some View {
        modifier(CWGlassModifier(glass: glass, shape: shape))
    }

    @ViewBuilder
    func cwGlassButtonStyle(prominent: Bool = false) -> some View {
        if #available(iOS 26.0, *) {
            if prominent { self.buttonStyle(.glassProminent) } else { self.buttonStyle(.glass) }
        } else {
            if prominent { self.buttonStyle(.borderedProminent) } else { self.buttonStyle(.bordered) }
        }
    }
}

struct CWGlassRowBackground: View {
    var body: some View {
        if #available(iOS 26.0, *) {
            Rectangle().fill(Color.clear)
                .glassEffect(.regular, in: Rectangle())
        } else {
            Rectangle().fill(.ultraThinMaterial)
                .overlay(Rectangle().fill(Color.white.opacity(0.04)))
        }
    }
}

// MARK: onChange（两参数版本）

private struct CWOnChangeModifier<V: Equatable>: ViewModifier {
    let value: V
    let initial: Bool
    let action: (V, V) -> Void
    @State private var previous: V?

    func body(content: Content) -> some View {
        if #available(iOS 17.0, *) {
            content.onChange(of: value, initial: initial) { old, new in action(old, new) }
        } else {
            content
                .onAppear {
                    if previous == nil { previous = value }
                    if initial { action(value, value) }
                }
                .onChange(of: value) { new in
                    let old = previous ?? new
                    previous = new
                    action(old, new)
                }
        }
    }
}

extension View {
    func cwOnChange<V: Equatable>(of value: V, initial: Bool = false, _ action: @escaping (V, V) -> Void) -> some View {
        modifier(CWOnChangeModifier(value: value, initial: initial, action: action))
    }

    func cwOnChange<V: Equatable>(of value: V, initial: Bool = false, _ action: @escaping () -> Void) -> some View {
        modifier(CWOnChangeModifier(value: value, initial: initial, action: { _, _ in action() }))
    }
}

// MARK: Navigation

/// 等价于 NavigationStack(path:) + navigationDestination(for:)。
/// iOS 15 上用 NavigationView + 隐藏的 NavigationLink 链模拟路径栈。
struct CWPathStack<Element: Hashable, Root: View, Destination: View>: View {
    @Binding var path: [Element]
    let root: Root
    let destination: (Element) -> Destination

    init(path: Binding<[Element]>, @ViewBuilder root: () -> Root, @ViewBuilder destination: @escaping (Element) -> Destination) {
        self._path = path
        self.root = root()
        self.destination = destination
    }

    var body: some View {
        if #available(iOS 16.0, *) {
            NavigationStack(path: $path) {
                root.navigationDestination(for: Element.self) { destination($0) }
            }
            .cwSoftTopEdge()
        } else {
            NavigationView {
                root.background(link(at: 0))
            }
            .navigationViewStyle(.stack)
        }
    }

    private func link(at index: Int) -> AnyView {
        let isActive = Binding<Bool>(
            get: { path.count > index },
            set: { active in
                if !active, path.count > index { path.removeLast(path.count - index) }
            }
        )
        return AnyView(
            NavigationLink(isActive: isActive) {
                if index < path.count {
                    destination(path[index]).background(link(at: index + 1))
                }
            } label: { EmptyView() }
            .hidden()
        )
    }
}

/// 等价于不带路径的 NavigationStack。
struct CWNavigationStack<Content: View>: View {
    let content: Content
    init(@ViewBuilder content: () -> Content) { self.content = content() }

    var body: some View {
        if #available(iOS 16.0, *) {
            NavigationStack { content }
                .cwSoftTopEdge()
        } else {
            NavigationView { content }.navigationViewStyle(.stack)
        }
    }
}

extension View {
    /// 等价于 navigationDestination(item:)。
    @ViewBuilder
    func cwNavigationDestination<Item: Hashable, D: View>(item: Binding<Item?>, @ViewBuilder destination: @escaping (Item) -> D) -> some View {
        if #available(iOS 17.0, *) {
            self.navigationDestination(item: item, destination: destination)
        } else {
            self.background(
                NavigationLink(
                    isActive: Binding(get: { item.wrappedValue != nil }, set: { if !$0 { item.wrappedValue = nil } })
                ) {
                    if let value = item.wrappedValue { destination(value) }
                } label: { EmptyView() }
                .hidden()
            )
        }
    }

    @ViewBuilder
    func cwNavigationBarBackgroundVisible() -> some View {
        if #available(iOS 26.0, *) {
            // iOS 26：顶栏底下不用实心栏背景，统一用 soft 遮罩
            self.scrollEdgeEffectStyle(.soft, for: .top)
        } else if #available(iOS 16.0, *) {
            self.toolbarBackground(.visible, for: .navigationBar)
        } else {
            self
        }
    }

    @ViewBuilder
    func cwTabBarHidden(_ hidden: Bool) -> some View {
        if #available(iOS 18.0, *) {
            self.toolbarVisibility(hidden ? .hidden : .visible, for: .tabBar)
        } else if #available(iOS 16.0, *) {
            self.toolbar(hidden ? .hidden : .visible, for: .tabBar)
        } else {
            self
        }
    }

    /// iOS 26：顶栏底下的滚动遮罩统一用 soft。
    @ViewBuilder
    func cwSoftTopEdge() -> some View {
        if #available(iOS 26.0, *) {
            self.scrollEdgeEffectStyle(.soft, for: .top)
        } else {
            self
        }
    }

    @ViewBuilder
    func cwScrollContentBackgroundHidden() -> some View {
        if #available(iOS 16.0, *) {
            self.scrollContentBackground(.hidden)
        } else {
            // iOS 15 没有 scrollContentBackground，List 底下的 UITableView 会露出系统灰底
            self.onAppear { UITableView.appearance().backgroundColor = .clear }
        }
    }

    /// List 行背景：替换系统默认的灰色分组单元格，改成和其他卡片一样的玻璃。
    func cwGlassListRow() -> some View {
        listRowBackground(CWGlassRowBackground())
    }

    @ViewBuilder
    func cwScrollBounceBasedOnSize() -> some View {
        if #available(iOS 16.4, *) {
            self.scrollBounceBehavior(.basedOnSize)
        } else {
            self
        }
    }

    @ViewBuilder
    func cwPresentationDetentsMediumLarge() -> some View {
        if #available(iOS 16.0, *) {
            self.presentationDetents([.medium, .large])
        } else {
            self
        }
    }

    @ViewBuilder
    func cwPresentationBackgroundThinMaterial() -> some View {
        if #available(iOS 16.4, *) {
            self.presentationBackground(.thinMaterial)
        } else {
            self
        }
    }

    @ViewBuilder
    func cwBold(_ active: Bool = true) -> some View {
        if #available(iOS 16.0, *) {
            self.bold(active)
        } else {
            self
        }
    }
}

// MARK: Photo picker（PHPicker，iOS 14+；与 PhotosPicker 是同一个系统相册界面）

struct CWPhotoPicker: UIViewControllerRepresentable {
    let onPick: (Data) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var config = PHPickerConfiguration()
        config.filter = .images
        config.selectionLimit = 1
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: PHPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let parent: CWPhotoPicker
        init(_ parent: CWPhotoPicker) { self.parent = parent }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            parent.dismiss()
            guard let provider = results.first?.itemProvider else { return }
            let onPick = parent.onPick
            provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
                guard let data else { return }
                DispatchQueue.main.async { onPick(data) }
            }
        }
    }
}

extension View {
    func cwPhotoPicker(isPresented: Binding<Bool>, onPick: @escaping (Data) -> Void) -> some View {
        sheet(isPresented: isPresented) {
            CWPhotoPicker(onPick: onPick).ignoresSafeArea()
        }
    }
}
