//
//  LCBrowseHome.swift
//  LiveContainerSwiftUI
//
//  The App Store-style front page of Browse: featured cards, top apps and
//  games in swipeable shelves, new & updated, categories and sources.
//  Search, a category or a source still show the plain list.
//

import SwiftUI

struct LCBrowseHomeSource: Identifiable {
    var id: URL { url }
    let url: URL
    let source: AltStoreSource
}

struct LCBrowseHome: View {
    let entries: [LCBrowseEntry]
    let categories: [LCBrowseCategory]
    let sources: [LCBrowseHomeSource]
    let onSelect: (LCBrowseEntry) -> Void
    let onCategory: (LCBrowseCategory) -> Void
    let onSource: (URL) -> Void
    let onSeeAll: (LCBrowseShelf) -> Void

    private var screenWidth: CGFloat { UIScreen.main.bounds.width }

    /// One entry per app (the same app in two sources shows once), in a
    /// daily order, so the front page changes a bit each day.
    private var unique: [LCBrowseEntry] {
        var seen = Set<String>()
        let day = Int(Date().timeIntervalSince1970 / 86400)
        return entries
            .filter { seen.insert($0.app.bundleIdentifier).inserted }
            .sorted { stableHash($0.app.bundleIdentifier, day) < stableHash($1.app.bundleIdentifier, day) }
    }

    private func stableHash(_ text: String, _ seed: Int) -> UInt64 {
        var hash: UInt64 = 1469598103934665603 &+ UInt64(seed)
        for byte in text.utf8 { hash = (hash ^ UInt64(byte)) &* 1099511628211 }
        return hash
    }

    private var featured: [LCBrowseEntry] {
        let withPictures = unique.filter { !$0.app.screenshots.isEmpty }
        return Array((withPictures.count >= 3 ? withPictures : unique).prefix(6))
    }

    /// Full lists; the shelves show the first 12 and "See All" opens the rest.
    private var topApps: [LCBrowseEntry] { unique.filter { $0.app.category != "games" } }
    private var topGames: [LCBrowseEntry] { unique.filter { $0.app.category == "games" } }

    private var newAndUpdated: [LCBrowseEntry] {
        unique
            .filter { $0.app.latestVersion?.releaseDate != nil }
            .sorted { ($0.app.latestVersion?.releaseDate ?? .distantPast) > ($1.app.latestVersion?.releaseDate ?? .distantPast) }
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 32) {
                if !featured.isEmpty {
                    featuredCarousel
                }
                if !topApps.isEmpty {
                    shelf(title: "Top Apps", subtitle: "From your sources", items: topApps)
                }
                if !newAndUpdated.isEmpty {
                    shelf(title: "New & Updated", subtitle: "Latest releases", items: newAndUpdated, showsDate: true)
                }
                if !topGames.isEmpty {
                    shelf(title: "Top Games", subtitle: "Play something new", items: topGames)
                }
                if categories.count > 1 {
                    categoryGrid
                }
                if !sources.isEmpty {
                    sourceShelf
                }
            }
            .padding(.vertical, 12)
        }
    }

    // MARK: Featured

    private var featuredCarousel: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionHeader("Featured", subtitle: nil)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 14) {
                    ForEach(featured) { entry in
                        LCBrowseFeaturedCard(entry: entry, width: screenWidth - 40)
                            .onTapGesture { onSelect(entry) }
                    }
                }
                .padding(.horizontal, 20)
                .lcScrollTargetLayout()
            }
            .lcPagingScroll()
        }
    }

    // MARK: Shelves (three rows that swipe sideways, like the App Store)

    private func shelf(title: String, subtitle: String?, items all: [LCBrowseEntry], showsDate: Bool = false) -> some View {
        let items = Array(all.prefix(12))
        let columns = stride(from: 0, to: items.count, by: 3).map { Array(items[$0..<min($0 + 3, items.count)]) }
        return VStack(alignment: .leading, spacing: 6) {
            Button {
                onSeeAll(LCBrowseShelf(title: title, entries: all))
            } label: {
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 6) {
                            Text(title).font(.system(size: 22, weight: .bold)).foregroundColor(.primary)
                            Image(systemName: "chevron.right")
                                .font(.system(size: 17, weight: .bold))
                                .foregroundColor(.secondary)
                        }
                        if let subtitle {
                            Text(subtitle).font(.system(size: 15)).foregroundColor(.secondary)
                        }
                    }
                    Spacer()
                    Text("See All").font(.system(size: 16)).foregroundColor(.accentColor)
                }
                .padding(.horizontal, 20)
                .contentShape(Rectangle())
            }
            .buttonStyle(BasicButtonStyle())
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 16) {
                    ForEach(columns.indices, id: \.self) { index in
                        VStack(spacing: 0) {
                            ForEach(Array(columns[index].enumerated()), id: \.element.id) { row, entry in
                                LCBrowseShelfRow(entry: entry, showsDivider: row < columns[index].count - 1, showsDate: showsDate)
                                    .contentShape(Rectangle())
                                    .onTapGesture { onSelect(entry) }
                            }
                        }
                        .frame(width: screenWidth - 56, alignment: .top)
                    }
                }
                .padding(.horizontal, 20)
                .lcScrollTargetLayout()
            }
            .lcPagingScroll()
        }
    }

    // MARK: Categories

    private var categoryGrid: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionHeader("Categories", subtitle: nil)
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 12) {
                ForEach(categories.filter { $0 != .all }) { item in
                    Button {
                        onCategory(item)
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: item.icon)
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundColor(.white)
                                .frame(width: 34, height: 34)
                                .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(color(for: item)))
                            Text(item.title)
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundColor(.primary)
                                .lineLimit(1)
                            Spacer(minLength: 0)
                        }
                        .padding(10)
                        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color(.secondarySystemGroupedBackground)))
                    }
                    .buttonStyle(BasicButtonStyle())
                }
            }
            .padding(.horizontal, 20)
        }
    }

    private func color(for category: LCBrowseCategory) -> Color {
        switch category.id {
        case "games": return .purple
        case "apps": return .blue
        case "utilities": return .gray
        case "entertainment": return .pink
        case "social": return .green
        case "photo-video": return .orange
        case "lifestyle": return .red
        case "developer": return .indigo
        default: return .teal
        }
    }

    // MARK: Sources

    private var sourceShelf: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionHeader("Sources", subtitle: "\(sources.count) added")
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 12) {
                    ForEach(sources) { item in
                        LCBrowseSourceCard(source: item.source)
                            .onTapGesture { onSource(item.url) }
                    }
                }
                .padding(.horizontal, 20)
            }
        }
    }

    private func sectionHeader(_ title: String, subtitle: String?) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title).font(.system(size: 22, weight: .bold))
            if let subtitle {
                Text(subtitle).font(.system(size: 15)).foregroundColor(.secondary)
            }
        }
        .padding(.horizontal, 20)
    }
}

// MARK: - Cards

private func lcBrowseTint(_ entry: LCBrowseEntry) -> Color {
    UserDefaults.standard.object(forKey: "dynamicColors") as? Bool ?? true
        ? (entry.app.tintColor ?? entry.source.tintColor ?? .accentColor) : .accentColor
}

private struct LCBrowseFeaturedCard: View {
    let entry: LCBrowseEntry
    let width: CGFloat

    var body: some View {
        let tint = lcBrowseTint(entry)
        ZStack(alignment: .bottom) {
            Group {
                if let shot = entry.app.screenshots.first {
                    AsyncImage(url: shot) { phase in
                        if let image = phase.image {
                            image.resizable().scaledToFill()
                        } else {
                            LinearGradient(colors: [tint, tint.opacity(0.6)], startPoint: .topLeading, endPoint: .bottomTrailing)
                        }
                    }
                } else {
                    LinearGradient(colors: [tint, tint.opacity(0.55)], startPoint: .topLeading, endPoint: .bottomTrailing)
                        .overlay(
                            SourceIconView(url: entry.app.iconURL)
                                .frame(width: 110, height: 110)
                                .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                                .shadow(radius: 12)
                                .offset(y: -30)
                        )
                }
            }
            .frame(width: width, height: 250)
            .clipped()

            HStack(spacing: 12) {
                SourceIconView(url: entry.app.iconURL)
                    .frame(width: 48, height: 48)
                    .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                VStack(alignment: .leading, spacing: 1) {
                    Text(entry.app.name)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(.white)
                        .lineLimit(1)
                    Text(entry.app.subtitle ?? entry.app.developerName ?? entry.source.name)
                        .font(.system(size: 13))
                        .foregroundColor(.white.opacity(0.8))
                        .lineLimit(1)
                }
                Spacer(minLength: 6)
                LCBrowseGetButton(entry: entry, tint: tint)
            }
            .padding(14)
            .frame(width: width)
            .background(.ultraThinMaterial.opacity(0.95))
            .environment(\.colorScheme, .dark)
        }
        .frame(width: width, height: 250)
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .shadow(color: .black.opacity(0.12), radius: 10, y: 4)
        .contentShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
    }
}

private struct LCBrowseShelfRow: View {
    let entry: LCBrowseEntry
    let showsDivider: Bool
    var showsDate = false

    private var detail: String {
        if showsDate, let date = entry.app.latestVersion?.releaseDate {
            let version = entry.app.latestVersion?.version ?? ""
            return "\(version) · \(date.formatted(.relative(presentation: .named)))"
        }
        return entry.app.subtitle ?? entry.app.developerName ?? entry.source.name
    }

    var body: some View {
        HStack(spacing: 12) {
            SourceIconView(url: entry.app.iconURL)
                .frame(width: 56, height: 56)
                .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous).stroke(Color.primary.opacity(0.1), lineWidth: 0.5))
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.app.name)
                    .font(.system(size: 16))
                    .foregroundColor(.primary)
                    .lineLimit(1)
                Text(detail)
                    .font(.system(size: 13))
                    .foregroundColor(.secondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 6)
            LCBrowseGetButton(entry: entry, tint: lcBrowseTint(entry))
        }
        .padding(.vertical, 9)
        .frame(height: 78)
        .overlay(alignment: .bottom) {
            if showsDivider { Divider().padding(.leading, 68) }
        }
    }
}

private struct LCBrowseSourceCard: View {
    let source: AltStoreSource

    var body: some View {
        let tint = source.tintColor ?? .accentColor
        VStack(alignment: .leading, spacing: 0) {
            ZStack {
                if let header = source.headerURL {
                    AsyncImage(url: header) { phase in
                        if let image = phase.image { image.resizable().scaledToFill() } else { tint.opacity(0.8) }
                    }
                } else {
                    LinearGradient(colors: [tint, tint.opacity(0.6)], startPoint: .topLeading, endPoint: .bottomTrailing)
                }
            }
            .frame(width: 200, height: 80)
            .clipped()
            HStack(spacing: 10) {
                SourceIconView(url: source.iconURL)
                    .frame(width: 40, height: 40)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Color(.systemBackground), lineWidth: 2))
                    .offset(y: -14)
                VStack(alignment: .leading, spacing: 1) {
                    Text(source.name).font(.system(size: 15, weight: .semibold)).lineLimit(1)
                    Text(source.apps.count == 1 ? "1 app" : "\(source.apps.count) apps")
                        .font(.system(size: 12)).foregroundColor(.secondary)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 8)
        }
        .frame(width: 200)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
    }
}

// MARK: - Paging (iOS 17+; plain scrolling before that)

extension View {
    @ViewBuilder
    func lcPagingScroll() -> some View {
        if #available(iOS 17.0, *) {
            self.scrollTargetBehavior(.viewAligned)
        } else {
            self
        }
    }

    @ViewBuilder
    func lcScrollTargetLayout() -> some View {
        if #available(iOS 17.0, *) {
            self.scrollTargetLayout()
        } else {
            self
        }
    }
}
