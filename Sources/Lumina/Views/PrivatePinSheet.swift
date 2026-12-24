import SwiftUI
import AppKit

enum PrivatePinSheetMode {
    case setup
    case unlock
    case changePin
}

/// Minimalist 4-digit PIN sheet for Lumina Private Space.
/// Supports direct keyboard typing (auto-submits on 4th digit), clickable keypad,
/// progressive lockout cooldown countdown, and safe vault reset. No Touch ID required.
struct PrivatePinSheet: View {
    @Environment(\.dismiss) private var dismiss

    let mode: PrivatePinSheetMode
    let onSuccess: () -> Void
    var onResetSpace: (() -> Void)? = nil

    @State private var step = 0
    @State private var digits = ""
    @State private var firstPin = ""
    @State private var verifiedOldPin = ""
    @State private var errorText: String?
    @State private var isBusy = false
    @State private var cooldownRemaining = 0
    @State private var cooldownTimer: Timer?
    @State private var shakeOffset: CGFloat = 0
    @State private var keyMonitor: Any?
    @State private var confirmReset = false

    private var headline: String {
        switch mode {
        case .setup:
            return step == 0 ? "启用隐私空间" : "确认 4 位数字密码"
        case .unlock:
            return "解锁隐私空间"
        case .changePin:
            if step == 0 { return "验证当前密码" }
            if step == 1 { return "输入新的 4 位密码" }
            return "确认新密码"
        }
    }

    private var subtitle: String {
        switch mode {
        case .setup:
            return step == 0
                ? "设置 4 位数字密码，隐私库数据与封面将独立加密隔离，关闭应用自动锁定"
                : "请再次输入相同的 4 位数字密码"
        case .unlock:
            return "输入 4 位数字密码进入独立隐私空间（不记录任何日志）"
        case .changePin:
            if step == 0 { return "请输入当前的 4 位数字密码" }
            if step == 1 { return "密码修改仅重加密密钥头，不影响现有媒体与进度" }
            return "请再次输入新的 4 位数字密码"
        }
    }

    var body: some View {
        VStack(spacing: 20) {
            HStack {
                Spacer()
                Button { dismiss() } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }

            VStack(spacing: 10) {
                ZStack {
                    Circle()
                        .fill(Color.indigo.opacity(0.22))
                        .frame(width: 56, height: 56)
                    Image(systemName: mode == .unlock ? "key.fill" : "lock.shield.fill")
                        .font(.system(size: 24, weight: .semibold))
                        .foregroundStyle(Color.indigo.opacity(0.95))
                }

                Text(headline)
                    .font(.title3.weight(.bold))
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 300)
            }

            // 4-digit PIN boxes
            HStack(spacing: 14) {
                ForEach(0..<4, id: \.self) { idx in
                    let filled = idx < digits.count
                    ZStack {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(filled ? Color.indigo.opacity(0.22) : Color.white.opacity(0.06))
                            .frame(width: 50, height: 58)
                            .overlay(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .stroke(
                                        filled ? Color.indigo.opacity(0.85) : Color.white.opacity(0.16),
                                        lineWidth: filled ? 1.5 : 1
                                    )
                            )
                        if filled {
                            Circle()
                                .fill(.white)
                                .frame(width: 12, height: 12)
                                .transition(.scale.combined(with: .opacity))
                        }
                    }
                }
            }
            .offset(x: shakeOffset)
            .animation(.easeOut(duration: 0.12), value: digits)

            // Status / error / cooldown line
            Group {
                if cooldownRemaining > 0 {
                    Label("尝试次数过多，请等待 \(cooldownRemaining) 秒后重试", systemImage: "clock.badge.exclamationmark")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.orange)
                } else if isBusy {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text("正在校验密钥...")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else if let errorText {
                    Text(errorText)
                        .font(.caption)
                        .foregroundStyle(.orange)
                } else {
                    Text("直接用键盘输入 4 位数字即可自动提交")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(height: 18)

            // Compact clickable numeric keypad
            VStack(spacing: 10) {
                keypadRow(["1", "2", "3"])
                keypadRow(["4", "5", "6"])
                keypadRow(["7", "8", "9"])
                HStack(spacing: 12) {
                    Color.clear.frame(width: 68, height: 42)
                    keypadButton("0")
                    Button {
                        deleteDigit()
                    } label: {
                        Image(systemName: "delete.left")
                            .font(.body.weight(.medium))
                            .frame(width: 68, height: 42)
                            .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(digits.isEmpty || isBusy || cooldownRemaining > 0)
                }
            }
            .padding(.top, 2)

            if mode == .unlock, onResetSpace != nil {
                Button("忘记密码？重置并清空隐私空间") {
                    confirmReset = true
                }
                .buttonStyle(.plain)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .padding(.top, 4)
            }
        }
        .padding(24)
        .frame(width: 370)
        .background(Color(red: 0.085, green: 0.09, blue: 0.115))
        .onAppear {
            refreshCooldown()
            installKeyMonitor()
        }
        .onDisappear {
            cooldownTimer?.invalidate()
            cooldownTimer = nil
            if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
            keyMonitor = nil
        }
        .confirmationDialog("确定彻底重置隐私空间？", isPresented: $confirmReset) {
            Button("清空隐私空间全部数据并重设密码", role: .destructive) {
                onResetSpace?()
                dismiss()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("隐私空间使用硬件绑定加密，忘记密码无法找回。重置只会清空隐私空间内的媒体库与记录，不会影响普通媒体库。")
        }
    }

    private func keypadRow(_ items: [String]) -> some View {
        HStack(spacing: 12) {
            ForEach(items, id: \.self) { num in
                keypadButton(num)
            }
        }
    }

    private func keypadButton(_ num: String) -> some View {
        Button {
            appendDigit(num)
        } label: {
            Text(num)
                .font(.title3.monospacedDigit().weight(.medium))
                .frame(width: 68, height: 42)
                .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(.white.opacity(0.1), lineWidth: 0.7))
        }
        .buttonStyle(.plain)
        .disabled(isBusy || cooldownRemaining > 0)
    }

    private func appendDigit(_ d: String) {
        guard !isBusy, cooldownRemaining == 0, digits.count < 4 else { return }
        errorText = nil
        digits.append(d)
        if digits.count == 4 {
            let entered = digits
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                submitPin(entered)
            }
        }
    }

    private func deleteDigit() {
        guard !isBusy, !digits.isEmpty else { return }
        digits.removeLast()
    }

    private func submitPin(_ entered: String) {
        switch mode {
        case .setup:
            if step == 0 {
                firstPin = entered
                digits = ""
                step = 1
            } else {
                guard entered == firstPin else {
                    triggerError("两次输入的密码不一致，请重新设置")
                    firstPin = ""
                    step = 0
                    return
                }
                isBusy = true
                Task.detached(priority: .userInitiated) {
                    do {
                        try PrivateSpaceManager.shared.setupNewSpace(pin: entered)
                        await MainActor.run {
                            isBusy = false
                            onSuccess()
                            dismiss()
                        }
                    } catch {
                        await MainActor.run {
                            isBusy = false
                            triggerError(error.localizedDescription)
                        }
                    }
                }
            }

        case .unlock:
            isBusy = true
            Task.detached(priority: .userInitiated) {
                do {
                    try PrivateSpaceManager.shared.unlock(pin: entered)
                    await MainActor.run {
                        isBusy = false
                        onSuccess()
                        dismiss()
                    }
                } catch let err as PrivatePinError {
                    await MainActor.run {
                        isBusy = false
                        if case .lockedOut(let secs) = err {
                            startCooldown(seconds: secs)
                            digits = ""
                        } else {
                            triggerError(err.localizedDescription)
                        }
                    }
                } catch {
                    await MainActor.run {
                        isBusy = false
                        triggerError(error.localizedDescription)
                    }
                }
            }

        case .changePin:
            if step == 0 {
                isBusy = true
                Task.detached(priority: .userInitiated) {
                    do {
                        try PrivateSpaceManager.shared.unlock(pin: entered)
                        await MainActor.run {
                            isBusy = false
                            verifiedOldPin = entered
                            digits = ""
                            step = 1
                        }
                    } catch let err as PrivatePinError {
                        await MainActor.run {
                            isBusy = false
                            if case .lockedOut(let secs) = err {
                                startCooldown(seconds: secs)
                                digits = ""
                            } else {
                                triggerError(err.localizedDescription)
                            }
                        }
                    } catch {
                        await MainActor.run {
                            isBusy = false
                            triggerError(error.localizedDescription)
                        }
                    }
                }
            } else if step == 1 {
                firstPin = entered
                digits = ""
                step = 2
            } else {
                guard entered == firstPin else {
                    triggerError("两次输入的新密码不一致，请重输")
                    firstPin = ""
                    step = 1
                    return
                }
                let oldP = verifiedOldPin
                isBusy = true
                Task.detached(priority: .userInitiated) {
                    do {
                        try PrivateSpaceManager.shared.changePin(oldPin: oldP, newPin: entered)
                        await MainActor.run {
                            isBusy = false
                            onSuccess()
                            dismiss()
                        }
                    } catch {
                        await MainActor.run {
                            isBusy = false
                            triggerError(error.localizedDescription)
                        }
                    }
                }
            }
        }
    }

    private func triggerError(_ message: String) {
        errorText = message
        digits = ""
        withAnimation(.easeInOut(duration: 0.06)) { shakeOffset = -10 }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.07) {
            withAnimation(.easeInOut(duration: 0.06)) { shakeOffset = 10 }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) {
            withAnimation(.easeInOut(duration: 0.06)) { shakeOffset = -6 }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.21) {
            withAnimation(.easeInOut(duration: 0.06)) { shakeOffset = 0 }
        }
    }

    private func refreshCooldown() {
        let rem = PrivateSpaceManager.shared.remainingCooldownSeconds()
        if rem > 0 {
            startCooldown(seconds: rem)
        }
    }

    private func startCooldown(seconds: Int) {
        cooldownTimer?.invalidate()
        cooldownRemaining = seconds
        errorText = nil
        cooldownTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { _ in
            Task { @MainActor in
                if cooldownRemaining <= 1 {
                    cooldownRemaining = 0
                    cooldownTimer?.invalidate()
                    cooldownTimer = nil
                } else {
                    cooldownRemaining -= 1
                }
            }
        }
    }

    private func installKeyMonitor() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode == 53 { // Escape
                dismiss()
                return nil
            }
            if event.keyCode == 51 { // Backspace
                deleteDigit()
                return nil
            }
            if let chars = event.characters, chars.count == 1, chars.first?.isNumber == true {
                appendDigit(chars)
                return nil
            }
            return event
        }
    }
}
