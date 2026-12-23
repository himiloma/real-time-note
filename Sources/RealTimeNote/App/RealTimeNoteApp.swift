import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Needed so windows come to the front when launched via `swift run`.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

@main
struct RealTimeNoteApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var appState = AppState()

    var body: some Scene {
        Window("RealTimeNote", id: "main") {
            MainWorkspaceView()
                .environment(appState)
                .frame(minWidth: 960, minHeight: 620)
        }
        .defaultSize(width: 1280, height: 820)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("新建笔记") { appState.newSession() }
                    .keyboardShortcut("n", modifiers: .command)
                    .disabled(appState.isRecording || appState.isImportingFile || appState.isBackfilling)

                Button("导入音视频新建笔记…") { appState.presentImportNewSessionPanel() }
                    .keyboardShortcut("o", modifiers: .command)
                    .disabled(appState.isRecording || appState.isImportingFile || appState.isBackfilling)

                Button("接续补录前置录音…") { appState.presentBackfillPanel() }
                    .disabled(appState.isImportingFile)

                Divider()

                Button("导出文稿…") { appState.exportMarkdown() }
                    .keyboardShortcut("e", modifiers: .command)
                    .disabled(appState.session.draftMarkdown.isEmpty
                              && appState.session.cleanedBlocks.isEmpty
                              && appState.session.segments.isEmpty)
            }

            CommandMenu("记录") {
                Button(appState.isRecording ? "停止记录" : "开始记录") { appState.toggleRecording() }
                    .keyboardShortcut("r", modifiers: .command)
                    .disabled(appState.isImportingFile)

                Button("立即整理") { appState.flushPendingChunkManually() }
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(appState.pendingSegments.isEmpty)

                Divider()

                Button(appState.showDraftPane ? "收起智能文稿" : "展开智能文稿") {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        appState.showDraftPane.toggle()
                    }
                }
            }
        }

        MenuBarExtra {
            MenuBarContent()
                .environment(appState)
        } label: {
            Image(systemName: appState.isRecording ? "waveform" : "mic.fill")
        }

        Settings {
            SettingsView()
                .environment(appState)
        }
    }
}

private struct MenuBarContent: View {
    @Environment(AppState.self) private var state
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Text(state.isRecording ? "● 正在记录" : "准备就绪")
        Button(state.isRecording ? "停止记录" : "开始记录") { state.toggleRecording() }
            .disabled(state.isImportingFile)
        Button("立即整理") { state.flushPendingChunkManually() }
            .disabled(state.pendingSegments.isEmpty)
        Divider()
        Button("显示主窗口") {
            openWindow(id: "main")
            state.showMainWindow()
        }
        Divider()
        Button("退出 RealTimeNote") { NSApp.terminate(nil) }
    }
}
