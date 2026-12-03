import SwiftUI
import UIKit

/// App-wide notices about calls, shown over whatever screen is up: today,
/// "Call dropped — connection lost" when the core ended a connected call
/// because its gateway instance went away; and "Holding for you" when the
/// PBX released the call into a Hold for me wait.
struct CallNotices: ViewModifier {
    @ObservedObject private var callManager = CallManager.shared

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .top) {
                if let notice = callManager.droppedCallNotice {
                    Banner(message: .error(notice.message)) {
                        callManager.droppedCallNotice = nil
                    }
                    .padding(.horizontal, Space.screenMargin)
                    .padding(.top, Space.xs)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .accessibilityIdentifier("notice.callDropped")
                    .task(id: notice.id) {
                        UIAccessibility.post(notification: .announcement, argument: notice.message)
                        try? await Task.sleep(for: .seconds(6))
                        if callManager.droppedCallNotice?.id == notice.id {
                            callManager.droppedCallNotice = nil
                        }
                    }
                }
            }
            .overlay(alignment: .top) {
                if let notice = callManager.heldForYouNotice, callManager.droppedCallNotice == nil {
                    Banner(message: .info(notice.message)) {
                        callManager.heldForYouNotice = nil
                    }
                    .padding(.horizontal, Space.screenMargin)
                    .padding(.top, Space.xs)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .accessibilityIdentifier("notice.heldForYou")
                    .task(id: notice.id) {
                        UIAccessibility.post(notification: .announcement, argument: notice.message)
                        try? await Task.sleep(for: .seconds(6))
                        if callManager.heldForYouNotice?.id == notice.id {
                            callManager.heldForYouNotice = nil
                        }
                    }
                }
            }
            .overlay(alignment: .top) {
                if let notice = callManager.encryptionRefusedNotice {
                    Banner(message: .error(notice.message)) {
                        callManager.encryptionRefusedNotice = nil
                    }
                    .padding(.horizontal, Space.screenMargin)
                    .padding(.top, Space.xs)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .accessibilityIdentifier("notice.encryptionRequired")
                    .task(id: notice.id) {
                        UIAccessibility.post(notification: .announcement, argument: notice.message)
                        try? await Task.sleep(for: .seconds(8))
                        if callManager.encryptionRefusedNotice?.id == notice.id {
                            callManager.encryptionRefusedNotice = nil
                        }
                    }
                }
            }
            .overlay(alignment: .top) {
                if let notice = callManager.originateFailedNotice {
                    Banner(message: .error(notice.message)) {
                        callManager.originateFailedNotice = nil
                    }
                    .padding(.horizontal, Space.screenMargin)
                    .padding(.top, Space.xs)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .accessibilityIdentifier("notice.originateFailed")
                    .task(id: notice.id) {
                        UIAccessibility.post(notification: .announcement, argument: notice.message)
                        try? await Task.sleep(for: .seconds(6))
                        if callManager.originateFailedNotice?.id == notice.id {
                            callManager.originateFailedNotice = nil
                        }
                    }
                }
            }
            .animation(.smooth, value: callManager.originateFailedNotice)
            .animation(.smooth, value: callManager.encryptionRefusedNotice)
            .animation(.smooth, value: callManager.droppedCallNotice)
            .animation(.smooth, value: callManager.heldForYouNotice)
    }
}
