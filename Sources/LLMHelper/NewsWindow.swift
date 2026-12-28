import AppKit
import SwiftUI

/// Fenêtre dédiée au fil d'actualités IA, startups, builders Claude Code, nouveaux modèles et baisses de prix.
/// Prend 0 place par défaut dans le popover (ouverte via l'icône 📰).
struct NewsFeedWindowView: View {
    @EnvironmentObject var news: ModelNewsStore
    @State private var category: NewsCategory = .all
    @State private var query: String = ""

    private var filtered: [ModelNewsItem] {
        news.items.filter { item in
            if category != .all && item.category != category { return false }
            if !query.trimmingCharacters(in: .whitespaces).isEmpty {
                let q = query.lowercased()
                return item.title.lowercased().contains(q) || item.detail.lowercased().contains(q)
                    || (item.sourceName ?? "").lowercased().contains(q)
            }
            return true
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            // Barre supérieure
            HStack(spacing: 12) {
                Image(systemName: "newspaper.fill").font(.title3).foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Actualités, Builders & Modèles IA").font(.headline)
                    if let lr = news.lastRefresh {
                        Text("Mis à jour \(Fmt.ago(lr)) · \(news.items.count) articles")
                            .font(.caption2).foregroundStyle(.secondary)
                    } else {
                        Text("Claude Code, startups IA, nouveaux modèles & baisses de tarifs")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                TextField("Rechercher…", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 170)
                Button {
                    Task { await news.refreshFeeds() }
                } label: {
                    if news.isRefreshing { ProgressView().controlSize(.small) }
                    else { Label("Actualiser", systemImage: "arrow.clockwise") }
                }
                .controlSize(.small)
                .disabled(news.isRefreshing)
            }
            .padding(14)

            // Filtres par catégorie
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(NewsCategory.allCases) { cat in
                        let on = category == cat
                        Button {
                            withAnimation(.easeInOut(duration: 0.15)) { category = cat }
                        } label: {
                            Text(cat.rawValue)
                                .font(.system(size: 11.5, weight: on ? .semibold : .regular))
                                .padding(.horizontal, 11).padding(.vertical, 5)
                                .background(Capsule().fill(on ? Color.accentColor : Color.primary.opacity(0.08)))
                                .foregroundStyle(on ? .white : .primary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 10)
            }

            Divider()

            // Liste complète scrollable
            if filtered.isEmpty {
                VStack(spacing: 10) {
                    Spacer()
                    if news.isRefreshing {
                        ProgressView()
                        Text("Récupération des actualités IA…").font(.subheadline).foregroundStyle(.secondary)
                    } else {
                        Image(systemName: "sparkles").font(.largeTitle).foregroundStyle(.tertiary)
                        Text("Aucun article trouvé pour ce filtre.")
                            .font(.subheadline).foregroundStyle(.secondary)
                        Button("Actualiser le fil") { Task { await news.refreshFeeds() } }
                            .buttonStyle(.borderedProminent).controlSize(.small)
                    }
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(filtered) { item in
                            NewsArticleRow(item: item)
                        }
                    }
                    .padding(14)
                }
            }
        }
        .frame(minWidth: 640, idealWidth: 720, minHeight: 500, idealHeight: 580)
        .onAppear {
            if news.items.isEmpty || (news.lastRefresh.map { Date().timeIntervalSince($0) > 1800 } ?? true) {
                Task { await news.refreshFeeds() }
            }
        }
    }
}

private struct NewsArticleRow: View {
    let item: ModelNewsItem
    @State private var hovering = false

    private var badgeInfo: (text: String, color: Color) {
        switch item.kind {
        case "price_drop": return ("Prix", .green)
        case "new_model": return ("Nouveau modèle", .blue)
        case "builder": return ("Builder", Provider.claude.color)
        case "startup": return ("Startup", .purple)
        default: return ("Annonce", .secondary)
        }
    }

    var body: some View {
        Button {
            if let u = item.url, let url = URL(string: u) { NSWorkspace.shared.open(url) }
        } label: {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(badgeInfo.text)
                            .font(.system(size: 9.5, weight: .bold))
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Capsule().fill(badgeInfo.color.opacity(0.16)))
                            .foregroundStyle(badgeInfo.color)
                        if let src = item.sourceName {
                            Text(src).font(.system(size: 10, weight: .medium)).foregroundStyle(.secondary)
                        }
                        Text("· \(Fmt.ago(item.date))").font(.system(size: 10)).foregroundStyle(.tertiary)
                        Spacer()
                        if let pts = item.points, pts > 0 {
                            Label("\(pts)", systemImage: "arrow.up").font(.system(size: 10, weight: .semibold)).foregroundStyle(.orange)
                        }
                    }
                    Text(item.title)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(item.detail)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(hovering ? Color.accentColor : .secondary.opacity(0.5))
                    .padding(.top, 4)
            }
            .padding(12)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor).opacity(hovering ? 0.95 : 0.6))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Color.primary.opacity(hovering ? 0.14 : 0.06)))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}
