import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

struct MainTabView: View {
    @Environment(AppNavigationState.self) private var navigation
    @Environment(ApplicationSettings.self) private var applicationSettings
    @Environment(AppCurrentHerdSelection.self) private var herdSelection

    private var hasSelectedHerd: Bool { herdSelection.currentHerdID != nil }

    var body: some View {
        TabView(selection: Binding<AppTab>(
            get: { hasSelectedHerd ? navigation.selectedTab : .home },
            set: { if hasSelectedHerd { navigation.selectedTab = $0 } }
        )) {
            Tab("Home", systemImage: "house", value: AppTab.home) {
                HomeTabRootView()
            }

            if hasSelectedHerd {
                if applicationSettings.isDashboardEnabled {
                    Tab("Dashboard", systemImage: "rectangle.3.group", value: AppTab.dashboard) {
                        DashboardTabRootView()
                    }
                }

                Tab(value: AppTab.herd) {
                    HerdTabRootView(tab: .herd)
                } label: {
                    Label {
                        Text("YaHerd")
                    } icon: {
                        yaherdTabIcon
                    }
                }

                Tab("Search", systemImage: "magnifyingglass", value: AppTab.search, role: .search) {
                    HerdTabRootView(tab: .search)
                }
            }
        }
        .tabViewSearchActivation(.searchTabSelection)
        .yaherdTabBarMinimizeBehavior()
        .yaherdTabViewBottomAccessory(isVisible: hasSelectedHerd && navigation.showsAnimalListAccessory) {
            HerdTabBottomAccessory()
        }
        .appNavigationPresentations()
        .onChange(of: applicationSettings.isDashboardEnabled) { _, isEnabled in
            if !isEnabled && navigation.selectedTab == .dashboard {
                navigation.selectedTab = .home
            }
        }
    }

    @ViewBuilder
    private var yaherdTabIcon: some View {
#if canImport(UIKit)
        if let base = UIImage(named: "Cow") {
            let icon = base.scaled(to: CGSize(width: 32, height: 32))
            Image(uiImage: icon)
                .renderingMode(.template)
        } else {
            Image(systemName: "tag")
        }
#else
        Image(systemName: "tag")
#endif
    }
}

private extension View {
    func yaherdTabBarMinimizeBehavior() -> some View {
        tabBarMinimizeBehavior(.onScrollDown)
    }

    // Keep TabView's modifier hierarchy stable on every tab change.
    // The enabled overload was introduced in iOS 26.1.
    @ViewBuilder
    func yaherdTabViewBottomAccessory<Accessory: View>(
        isVisible: Bool,
        @ViewBuilder accessory: () -> Accessory
    ) -> some View {
        if #available(iOS 26.1, *) {
            tabViewBottomAccessory(isEnabled: isVisible, content: accessory)
        } else {
            tabViewBottomAccessory {
                if isVisible {
                    accessory()
                }
            }
        }
    }
}
