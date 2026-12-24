import CarPlay
import UIKit

/// CarPlay: 좋아요 · 최근 · 다운로드 목록과 지금 재생 화면
final class CarPlaySceneDelegate: UIResponder, CPTemplateApplicationSceneDelegate {
    private var controller: CPInterfaceController?

    func templateApplicationScene(_ templateApplicationScene: CPTemplateApplicationScene, didConnect interfaceController: CPInterfaceController) {
        controller = interfaceController
        Task { @MainActor in
            let tabs = CPTabBarTemplate(templates: [
                self.listTemplate(L("좋아요", "Liked"), icon: "heart.fill", tracks: Store.shared.favorites, ctx: L("좋아요 표시한 곡", "Liked Songs")),
                self.listTemplate(L("최근", "Recent"), icon: "clock.fill", tracks: Store.shared.recent, ctx: L("최근 재생", "Recent")),
                self.listTemplate(L("다운로드", "Downloads"), icon: "arrow.down.circle.fill", tracks: Downloads.shared.songs, ctx: L("다운로드", "Downloads")),
            ])
            try? await interfaceController.setRootTemplate(tabs, animated: false)
        }
    }

    func templateApplicationScene(_ templateApplicationScene: CPTemplateApplicationScene, didDisconnectInterfaceController interfaceController: CPInterfaceController) {
        controller = nil
    }

    @MainActor
    private func listTemplate(_ title: String, icon: String, tracks: [Track], ctx: String) -> CPListTemplate {
        let shown = Array(tracks.prefix(60))
        let items: [CPListItem] = shown.enumerated().map { i, t in
            let item = CPListItem(text: t.title, detailText: t.artist)
            item.handler = { [weak self] _, done in
                Task { @MainActor in
                    Player.shared.play(shown, at: i, context: ctx)
                    try? await self?.controller?.pushTemplate(CPNowPlayingTemplate.shared, animated: true)
                    done()
                }
            }
            return item
        }
        let list = CPListTemplate(title: title, sections: [CPListSection(items: items)])
        list.tabImage = UIImage(systemName: icon) ?? UIImage()
        if items.isEmpty { list.emptyViewTitleVariants = [L("곡이 없어요", "Nothing here")] }
        return list
    }
}
