//
//  JITRequestView.swift
//  JIT RPOQ
//
//  外部应用申请 JIT 时展示的启动面板：显示是哪个应用、进度、以及回跳。
//

import SwiftUI
import UIKit

struct JITRequestView: View {
    @EnvironmentObject var model: AppModel
    let request: JITRequest

    @State private var appeared = false
    @State private var icon: UIImage?

    private var phase: JITRequestPhase { model.requestPhase }

    private var steps: [String] {
        ["配对与隧道", "启动应用", "附加 JIT", "运行脚本", "保持会话"]
    }

    var body: some View {
        ZStack {
            Color.black.opacity(0.72)
                .ignoresSafeArea()
                .onTapGesture { }

            VStack(spacing: 0) {
                header
                Divider().overlay(Theme.stroke)
                stepList
                Divider().overlay(Theme.stroke)
                footer
            }
            .frame(maxWidth: 420)
            .background(Theme.card)
            .overlay(
                RoundedRectangle(cornerRadius: 26, style: .continuous)
                    .stroke(Theme.accent.opacity(0.28), lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
            .shadow(color: Theme.accent.opacity(0.16), radius: 30, y: 12)
            .padding(.horizontal, 24)
            .scaleEffect(appeared ? 1 : 0.94)
            .opacity(appeared ? 1 : 0)
        }
        .transition(.opacity)
        .onAppear {
            icon = model.icon(for: request.bundleID)
            withAnimation(.spring(response: 0.42, dampingFraction: 0.82)) {
                appeared = true
            }
        }
        .task(id: request.id) {
            await model.execute(request)
        }
    }

    // MARK: - 头部

    private var header: some View {
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                appIcon
                VStack(alignment: .leading, spacing: 3) {
                    Text(request.displayName)
                        .font(.system(size: 19, weight: .bold))
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(1)
                    Text(request.bundleID)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(Theme.textTertiary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }

            HStack(spacing: 6) {
                Image(systemName: "bolt.fill")
                    .font(.system(size: 11, weight: .bold))
                Text("\(request.displaySource) 申请开启 JIT")
                    .font(.system(size: 12, weight: .semibold))
            }
            .foregroundStyle(Theme.accent)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Theme.accent.opacity(0.12))
            .clipShape(Capsule())

            if request.script != nil {
                HStack(spacing: 5) {
                    Image(systemName: "curlybraces")
                        .font(.system(size: 10, weight: .bold))
                    Text(request.scriptRequired ? "需要脚本（已随申请传入）" : "随申请附带脚本")
                        .font(.system(size: 11, weight: .medium))
                }
                .foregroundStyle(Theme.accent2)
            }
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 20)
    }

    private var appIcon: some View {
        Group {
            if let icon {
                Image(uiImage: icon)
                    .resizable()
                    .scaledToFill()
            } else {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Theme.cardAlt)
                    .overlay(
                        Image(systemName: "app.fill")
                            .font(.system(size: 22))
                            .foregroundStyle(Theme.textTertiary)
                    )
            }
        }
        .frame(width: 54, height: 54)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color.white.opacity(0.1), lineWidth: 1)
        )
    }

    // MARK: - 进度

    private var stepList: some View {
        VStack(spacing: 0) {
            progressBar
                .padding(.horizontal, 22)
                .padding(.top, 18)

            VStack(spacing: 10) {
                ForEach(Array(steps.enumerated()), id: \.offset) { index, text in
                    HStack(spacing: 10) {
                        marker(index: index)
                        Text(text)
                            .font(.system(size: 13, weight: index == phase.stepIndex ? .semibold : .regular))
                            .foregroundStyle(color(for: index))
                        Spacer(minLength: 0)
                    }
                }
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 18)
        }
    }

    private var progressBar: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Theme.cardAlt)
                Capsule()
                    .fill(
                        LinearGradient(
                            colors: [Theme.accent, Theme.accent.opacity(0.65)],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    )
                    .frame(width: max(8, geo.size.width * phase.progress))
                    .animation(.easeInOut(duration: 0.42), value: phase.progress)
            }
        }
        .frame(height: 6)
    }

    @ViewBuilder
    private func marker(index: Int) -> some View {
        let done = index < phase.stepIndex || phase == .finished
        let current = index == phase.stepIndex && phase != .finished
        ZStack {
            Circle()
                .fill(done ? Theme.accent : (current ? Theme.accent.opacity(0.18) : Theme.cardAlt))
                .frame(width: 18, height: 18)
            if done {
                Image(systemName: "checkmark")
                    .font(.system(size: 9, weight: .heavy))
                    .foregroundStyle(Theme.background)
            } else if current {
                ProgressView()
                    .controlSize(.mini)
                    .tint(Theme.accent)
            }
        }
    }

    private func color(for index: Int) -> Color {
        if index <= phase.stepIndex { return Theme.textPrimary }
        return Theme.textTertiary
    }

    // MARK: - 底部

    private var footer: some View {
        VStack(spacing: 12) {
            HStack(spacing: 8) {
                Text(statusText)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(statusColor)
                    .lineLimit(2)
                Spacer(minLength: 0)
            }

            if isFailed {
                ActionButton(title: "关闭", systemImage: "xmark", prominent: true) {
                    model.cancelIncomingRequest()
                }
            } else if phase == .finished || phase == .returning {
                ActionButton(title: returnLabel, systemImage: "arrow.uturn.left", prominent: true) {
                    model.returnToCaller()
                }
            } else {
                ActionButton(title: "取消", systemImage: "xmark") {
                    model.cancelIncomingRequest()
                }
            }
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 18)
    }

    private var isFailed: Bool {
        if case .failed = phase { return true }
        return false
    }

    private var statusText: String {
        switch phase {
        case .failed(let message): return message
        case .finished: return "JIT 已开启，会话会一直保持到目标应用退出"
        default: return phase.title + "…"
        }
    }

    private var statusColor: Color {
        switch phase {
        case .failed: return Theme.red
        case .finished, .returning: return Theme.green
        default: return Theme.textSecondary
        }
    }

    private var returnLabel: String {
        if let url = request.returnURL, let scheme = url.scheme {
            return "回到 \(scheme) 应用"
        }
        return "打开 \(request.displayName)"
    }
}