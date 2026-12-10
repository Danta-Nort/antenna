// SPDX-License-Identifier: AGPL-3.0-only
// The composer floating over the chat on Liquid Glass: "+" as its own round glass button outside the field, the field
// that grows with the text (up to six lines, then it scrolls), the camera and the microphone inside the field while
// it is empty and the Send button in their place once there is text. Above it, the reply or edit banner.

import SwiftUI

struct Composer: View {
    @Binding var draft: String
    var focused: FocusState<Bool>.Binding
    let replyingTo: ChatMessage?
    let editing: ChatMessage?
    let replyName: String
    /// The Send button's frame in global coordinates, for the sent bubble's inflate (a box: no redraw per frame).
    let sendFrame: FrameBox
    var onSend: () -> Void
    var onAttach: () -> Void
    var onCamera: () -> Void
    var onMic: () -> Void
    /// When set, the microphone records a voice message here (hold, slide to cancel, slide up to lock).
    var voiceChat: MediaChat? = nil
    /// Photos, files, the camera and voice: off in a chat with one of the contact's agents (its files would go to the
    /// link, not to the agent: text only there).
    var media = true
    var onCancelMode: () -> Void

    private var empty: Bool { draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        VStack(spacing: 6) {
            if let m = editing ?? replyingTo {
                banner(m)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            HStack(alignment: .bottom, spacing: 8) {
                if media {
                Button(action: onAttach) {
                    Image(systemName: "plus")
                        .font(.title3.weight(.medium))
                        .foregroundStyle(.primary)
                        .frame(width: 44, height: 44)
                        .contentShape(.circle)
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: .circle)
                .accessibilityLabel(tr("composerAttach"))
                .accessibilityIdentifier("composer.attach")
                }

                HStack(alignment: .bottom, spacing: 2) {
                    TextField(tr("groupComposerHint"), text: $draft, axis: .vertical)
                        .lineLimit(1...6)
                        .focused(focused)
                        .padding(.vertical, 11)
                        .padding(.leading, 16)
                        .accessibilityIdentifier("composer.field")
                    if empty && !media {
                        Color.clear.frame(width: 4, height: 44)
                    } else if empty {
                        Button(action: onCamera) {
                            Image(systemName: "camera").frame(width: 38, height: 44)
                        }
                        .accessibilityLabel(tr("composerCamera"))
                        .accessibilityIdentifier("composer.camera")
                        if let voiceChat {
                            VoiceRecorderButton(chat: voiceChat)
                                .frame(width: 38, height: 44)
                                .padding(.trailing, 4)
                        } else {
                            Button(action: onMic) {
                                Image(systemName: "mic").frame(width: 38, height: 44)
                            }
                            .padding(.trailing, 4)
                            .accessibilityLabel(tr("composerVoice"))
                            .accessibilityIdentifier("composer.mic")
                        }
                    } else {
                        Button(action: onSend) {
                            Image(systemName: editing != nil ? "checkmark.circle.fill" : "arrow.up.circle.fill")
                                .font(.system(.title, design: .rounded))
                                .symbolRenderingMode(.palette)
                                .foregroundStyle(.white, Color.accentColor)
                                .frame(width: 40, height: 44)
                                .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) { sendFrame.rect = $0 }
                        .padding(.trailing, 2)
                        .transition(.scale(scale: 0.4).combined(with: .opacity))
                        .accessibilityLabel(tr("composerSend"))
                        .accessibilityIdentifier("composer.send")
                    }
                }
                .font(.body)
                .foregroundStyle(.secondary)
                // The glass is the field's background, not a container around its controls: with the effect on the
                // row itself, accessibility (and so a test's tap) took Send for the whole 326-pt field, and a tap
                // aimed at Send landed in the text.
                .background {
                    Color.clear.glassEffect(.regular, in: .rect(cornerRadius: 22))
                }
                .animation(.spring(response: 0.28, dampingFraction: 0.8), value: empty)
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 6)
        .padding(.bottom, 6)
    }

    private func banner(_ m: ChatMessage) -> some View {
        HStack(spacing: 10) {
            Image(systemName: editing != nil ? "pencil" : "arrowshape.turn.up.left")
                .foregroundStyle(Color.accentColor)
            VStack(alignment: .leading, spacing: 1) {
                Text(editing != nil ? tr("msgEditing") : tr("msgReplyTo", ["name": replyName]))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                Text(m.text).font(.caption).lineLimit(1).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Button(action: onCancelMode) {
                Image(systemName: "xmark.circle.fill").font(.title3).foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(tr("commonCancel"))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .glassEffect(.regular, in: .rect(cornerRadius: 18))
        .accessibilityIdentifier("composer.banner")
    }
}
