//
//  NotificationViewController.swift
//  RelayNotificationContent
//
//  Expanded message notification drawn as a Relay chat: recent messages from
//  the app's encrypted snapshot, then the new message, in the chat theme.
//

import SwiftUI
import UIKit
import UserNotifications
import UserNotificationsUI

class NotificationViewController: UIViewController, UNNotificationContentExtension {
    private let host = ChatPreviewHost()
    private let maxHistory = 4
    /// The preview to show, and the width it was last laid out for: it's
    /// drawn again whenever this view's width changes.
    private var preview: ChatPreviewView?
    private var laidOutWidth: CGFloat = 0

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if view.bounds.width != laidOutWidth { layOutPreview() }
    }

    private func layOutPreview() {
        let width = view.bounds.width
        // No width yet: drawn on the first layout pass that has one.
        guard let preview, width > 0 else { return }
        laidOutWidth = width
        let height = host.show(preview, in: self, width: width)
        preferredContentSize = CGSize(width: width, height: height)
    }

    func didReceive(_ notification: UNNotification) {
        let content = notification.request.content
        let conversationId = content.userInfo["conversationId"] as? String ?? ""
        let snapshot = ChatPreviewStore.load()
        let conversation = conversationId.isEmpty ? nil : snapshot?.conversations.first { $0.id == conversationId }

        // History only when notifications are allowed to show message text.
        var history = ChatPreviewStore.notificationPreviewsFull ? (conversation?.messages ?? []) : []
        if let last = history.last, !last.outgoing, last.text == content.body {
            history.removeLast()
        }

        preview = ChatPreviewView(
            name: conversation?.name ?? content.title,
            isGroup: conversation?.isGroup ?? false,
            avatar: ChatPreviewStore.avatar(forConversationId: conversationId),
            history: Array(history.suffix(maxHistory)),
            pending: .incoming(content.body, sender: nil),
            theme: ChatPreviewTheme(snapshot: snapshot)
        )
        layOutPreview()
    }
}
