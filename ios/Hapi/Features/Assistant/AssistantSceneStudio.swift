import HapiClient
import HapiProtocol
import SwiftUI

// MARK: - Instant Local Scene Studio Draft Mode (0ms entry, zero spawn freeze)

enum SceneStudioDraft: Equatable {
    case createNew(referenceDoc: ReferenceDoc?)
    case optimize(scene: AssistantScene)

    var navTitle: String {
        switch self {
        case .createNew: "场景工坊"
        case .optimize(let scene): "优化 · \(scene.title)"
        }
    }

    var welcomeTitle: String {
        switch self {
        case .createNew(let doc):
            if let doc { return "基于《\(doc.fileName)》定制场景" }
            return "定制你的专属调查场景"
        case .optimize(let scene):
            return "优化「\(scene.title)」"
        }
    }

    var welcomeMessage: String {
        switch self {
        case .createNew(let doc):
            if doc != nil {
                return "已关联这份参考底稿。直接告诉我你想怎么核查、重点看哪些风险，或者直接发送让我为你生成场景草案。"
            }
            return "告诉我你想定制什么调查场景，或者直接把审单表、核查清单发给我，我会整理成专属工作台卡片。"
        case .optimize:
            return "告诉我你想调整哪些核查步骤、补充什么风险点，或改成怎样的报告格式。"
        }
    }

    var placeholder: String {
        switch self {
        case .createNew: "说说你想定制的场景，或添加审单表…"
        case .optimize(let scene): "说说想怎么调整「\(scene.title)」…"
        }
    }

    var referenceDoc: ReferenceDoc? {
        if case .createNew(let doc) = self { return doc }
        return nil
    }

    var starterChips: [(label: String, icon: String, prefill: String?, openAttachment: Bool)] {
        switch self {
        case .createNew(let doc):
            if doc != nil {
                return [
                    ("按这份底稿生成草案", "sparkle", "请仔细阅读这份参考底稿，提炼核心核查要点并生成可直接保存的场景草案。", false),
                    ("补充额外文件", "paperclip", nil, true),
                ]
            }
            return [
                ("上传审单表 / 范本", "doc.badge.plus", nil, true),
                ("固定模板出报告", "doc.richtext", "我想定制一个按固定格式输出尽调报告的场景，重点核查：", false),
                ("专项行业核查", "checklist", "我想定制一个专项合规核查场景，主要检查：", false),
            ]
        case .optimize:
            return [
                ("增加核查步骤", "plus.circle", "请在这个场景中增加以下核查步骤：", false),
                ("调整报告输出格式", "doc.text", "请调整这个场景最终报告的结构和重点：", false),
                ("上传参考标准", "paperclip", nil, true),
            ]
        }
    }

    func sessionTitle(for userInput: String) -> String {
        let clean = userInput
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        switch self {
        case .optimize(let scene):
            return "场景工坊 · 优化\(scene.title)"
        case .createNew(let doc):
            if !clean.isEmpty {
                let snippet = String(clean.prefix(14))
                return "场景工坊 · \(snippet)"
            }
            if let doc {
                let stem = (doc.fileName as NSString).deletingPathExtension
                return "场景工坊 · \(String(stem.prefix(14)))"
            }
            return "场景工坊 · 定制新场景"
        }
    }

    func buildMessage(userText: String) -> String {
        let body = userText.trimmingCharacters(in: .whitespacesAndNewlines)
        switch self {
        case .createNew(let doc):
            let userLine: String
            if let doc {
                let extra = body.isEmpty ? "请先梳理这份底稿的核心核查要点并生成场景草案。" : body
                userLine = "基于参考底稿《\(doc.fileName)》：\(extra)"
            } else {
                userLine = body.isEmpty ? "请帮我根据所附资料定制一个调查场景草案。" : body
            }
            let refHint = doc.map { "本次关联参考底稿 ID=\($0.id)，文件名=\($0.fileName)，请在草案的 referenceDocIds 中带上 [\"\($0.id)\"]。" } ?? ""
            return """
            \(userLine)

            <scene-studio-instructions>
            你正处于「场景工坊」创造模式，面向非技术业务同事。
            1. 全程使用简洁中文沟通，不展示代码、路径或开发术语；会话标题必须保持简洁中文（以「场景工坊 · 」开头），禁止使用英文标题。
            2. \(refHint)如涉及稳定核查清单或固定报告格式，可在 `.gemini/skills/custom-<slug>/SKILL.md` 创建专属技能，绝不修改内置 4 个核心技能或根目录 AGENTS.md。
            3. 一旦需求明确（或在用户上传底稿/说明后），必须在回复末尾输出一个 `qiqi-scene-draft` 代码块（JSON 包含 id、title、subtitle、icon、opensAttachment、skillSlug、referenceDocIds、summaryPoints、prompt），客户端会渲染为「场景草案卡」由用户点选保存生效。
            </scene-studio-instructions>
            """
        case .optimize(let scene):
            let userLine = body.isEmpty ? "我想优化「\(scene.title)」场景，请结合我上传的资料给出调整后的草案。" : "优化「\(scene.title)」：\(body)"
            let skillLine = scene.action.skillSlug.map { "关联技能：\($0)。" } ?? ""
            return """
            \(userLine)

            <scene-studio-instructions>
            当前正在优化已有场景：id=\(scene.id)，title=\(scene.title)，subtitle=\(scene.placeholder)，icon=\(scene.action.icon ?? "checklist")，opensAttachment=\(scene.opensAttachment)。\(skillLine)
            当前指令：
            \(scene.action.prompt)

            全程使用简洁中文沟通，禁止使用英文会话标题。按用户要求更新做法并按需维护 `.gemini/skills/custom-<slug>/SKILL.md`（不改动内置 4 个核心技能与 AGENTS.md），在回复末尾输出更新后的 `qiqi-scene-draft` 代码块（保留原 id 以便覆盖更新）供用户一键保存生效。
            </scene-studio-instructions>
            """
        }
    }
}

// MARK: - Scene Studio Prompt Builders

enum SceneStudioPrompts {
    static func promoteFromCase(caseTitle: String, caseFiles: [CaseFile]) -> String {
        let fileList = caseFiles.prefix(8).map(\.fileName).joined(separator: "、")
        return """
        请结合刚才「\(caseTitle)」的查证步骤与交付物（\(fileList.isEmpty ? "无附件" : fileList)），提炼成一个可复用的调查场景草案。

        <scene-studio-instructions>
        用户希望把刚刚完成的合规调查「\(caseTitle)」的做法沉淀为一个可复用自定义场景。
        1. 全程使用简洁中文，禁止使用英文标题（会话标题保持「场景工坊 · 」开头）。
        2. 提炼出通用的核查步骤、关注的风险点和交付物要求（脱敏去掉本案具体公司/自然人姓名）。
        3. 在 `.gemini/skills/custom-<slug>/SKILL.md` 写入可复用工作流（不碰内置 4 个核心技能和 AGENTS.md）。
        4. 直接在回复末尾输出一个 `qiqi-scene-draft` 代码块供用户预览并一键保存到工作台。
        </scene-studio-instructions>
        """
    }
}

struct FlowChipRow: View {
    let chips: [(label: String, icon: String, prefill: String?, openAttachment: Bool)]
    let onTap: ((label: String, icon: String, prefill: String?, openAttachment: Bool)) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(Array(chips.enumerated()), id: \.offset) { _, chip in
                    Button { onTap(chip) } label: {
                        HStack(spacing: 5.5) {
                            Image(systemName: chip.icon)
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(AssistantDesign.accent)
                            Text(chip.label)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(AssistantDesign.ink)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8.5)
                        .background(AssistantDesign.surface, in: Capsule())
                        .overlay(Capsule().strokeBorder(AssistantDesign.border, lineWidth: 0.5))
                    }
                    .buttonStyle(AssistantPressStyle(scale: 0.96))
                }
            }
        }
    }
}

// MARK: - Scene Draft Card Environment Action

struct SceneDraftSaveHandler {
    let save: @MainActor (SceneDraft) async throws -> Void
    let edit: @MainActor (SceneDraft) -> Void
}

private struct SceneDraftSaveHandlerKey: EnvironmentKey {
    static let defaultValue: SceneDraftSaveHandler? = nil
}

extension EnvironmentValues {
    var sceneDraftSaveHandler: SceneDraftSaveHandler? {
        get { self[SceneDraftSaveHandlerKey.self] }
        set { self[SceneDraftSaveHandlerKey.self] = newValue }
    }
}

// MARK: - Scene Draft Preview Card (Rendered inside AgentTextBlockView)

struct SceneDraftCardView: View {
    let draft: SceneDraft
    @Environment(\.sceneDraftSaveHandler) private var handler
    @State private var saving = false
    @State private var saved = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 11) {
                Image(systemName: AssistantScene.sfSymbol(for: draft.icon ?? "checklist"))
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(AssistantDesign.accent)
                    .frame(width: 40, height: 40)
                    .background(AssistantDesign.accentSoft, in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                VStack(alignment: .leading, spacing: 4) {
                    Text(draft.title)
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(AssistantDesign.ink)
                    HStack(spacing: 5) {
                        if draft.opensAttachment {
                            pill("自动拉起附件", accent: true)
                        }
                        if let slug = draft.skillSlug, !slug.isEmpty {
                            pill("专属工作流", accent: false)
                        }
                        if !draft.referenceDocIds.isEmpty {
                            pill("关联 \(draft.referenceDocIds.count) 底稿", accent: false)
                        }
                    }
                }
                Spacer(minLength: 0)
            }

            if !draft.summaryPoints.isEmpty {
                VStack(alignment: .leading, spacing: 7) {
                    ForEach(Array(draft.summaryPoints.enumerated()), id: \.offset) { _, point in
                        HStack(alignment: .top, spacing: 7) {
                            Circle()
                                .fill(AssistantDesign.accent)
                                .frame(width: 5, height: 5)
                                .padding(.top, 6)
                            Text(point)
                                .font(.caption)
                                .foregroundStyle(AssistantDesign.inkSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .padding(11)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(AssistantDesign.background, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(AssistantDesign.border, lineWidth: 0.5)
                )
            }

            HStack(spacing: 8) {
                Button {
                    guard let handler, !saving else { return }
                    saving = true
                    error = nil
                    Task {
                        defer { saving = false }
                        do {
                            try await handler.save(draft)
                            withAnimation(.snappy(duration: 0.22)) { saved = true }
                        } catch {
                            self.error = "保存失败，请重试"
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        if saving {
                            ProgressView().controlSize(.mini).tint(.white)
                        } else {
                            Image(systemName: saved ? "checkmark.circle.fill" : "checkmark")
                                .font(.subheadline.weight(.semibold))
                        }
                        Text(saved ? "已保存到工作台" : "保存到工作台")
                            .font(.subheadline.weight(.semibold))
                    }
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, minHeight: 40)
                    .background(AssistantDesign.accentGradient, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .opacity(saved ? 0.85 : 1)
                }
                .buttonStyle(AssistantPressStyle(scale: 0.97))
                .disabled(saving || handler == nil)

                if let handler {
                    Button {
                        handler.edit(draft)
                    } label: {
                        Text("微调")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(AssistantDesign.ink)
                            .padding(.horizontal, 16)
                            .frame(minHeight: 40)
                            .background(AssistantDesign.surfaceMuted, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .strokeBorder(AssistantDesign.border, lineWidth: 0.5)
                            )
                    }
                    .buttonStyle(AssistantPressStyle(scale: 0.96))
                }
            }

            if let error {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(AssistantDesign.report)
            }
        }
        .padding(14)
        .background(AssistantDesign.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(AssistantDesign.accentBorder, lineWidth: 1.0)
        )
        .shadow(color: AssistantDesign.accent.opacity(0.08), radius: 12, y: 4)
        .accessibilityIdentifier("assistant.scene-draft-card")
    }

    private func pill(_ title: String, accent: Bool) -> some View {
        Text(title)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(accent ? AssistantDesign.accent : AssistantDesign.inkMuted)
            .padding(.horizontal, 6.5)
            .padding(.vertical, 2)
            .background(accent ? AssistantDesign.accentSoft : AssistantDesign.surfaceMuted, in: Capsule())
    }
}

// MARK: - Scenario Editor Sheet (Manual Tweak / Rename / Icon Picker)

struct ScenarioEditorSheet: View {
    let initial: ClientQuickAction
    let onSave: @MainActor (ClientQuickAction) async throws -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var title: String
    @State private var subtitle: String
    @State private var icon: String
    @State private var opensAttachment: Bool
    @State private var prompt: String
    @State private var saving = false
    @State private var error: String?

    init(initial: ClientQuickAction, onSave: @escaping @MainActor (ClientQuickAction) async throws -> Void) {
        self.initial = initial
        self.onSave = onSave
        _title = State(initialValue: initial.title)
        _subtitle = State(initialValue: initial.subtitle ?? "")
        _icon = State(initialValue: initial.icon ?? "checklist")
        _opensAttachment = State(initialValue: initial.opensAttachment ?? false)
        _prompt = State(initialValue: initial.prompt)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("基本信息") {
                    TextField("场景名称", text: $title)
                    TextField("输入框提示语（可选）", text: $subtitle)
                    Toggle("选中时自动拉起附件", isOn: $opensAttachment)
                }

                Section("图标") {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 3), spacing: 8) {
                        ForEach(AssistantScene.curatedIcons, id: \.key) { item in
                            let selected = icon == item.key
                            Button {
                                icon = item.key
                            } label: {
                                VStack(spacing: 5) {
                                    Image(systemName: item.symbol)
                                        .font(.system(size: 16, weight: .semibold))
                                    Text(item.label)
                                        .font(.caption2)
                                }
                                .foregroundStyle(selected ? AssistantDesign.accent : AssistantDesign.inkSecondary)
                                .frame(maxWidth: .infinity, minHeight: 54)
                                .background(selected ? AssistantDesign.accentSoft : AssistantDesign.surfaceMuted, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .strokeBorder(selected ? AssistantDesign.accent : .clear, lineWidth: 1.2)
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 4)
                }

                Section("调查要求（人话即可）") {
                    TextEditor(text: $prompt)
                        .frame(minHeight: 110)
                        .font(.subheadline)
                }

                if let error {
                    Section {
                        Text(error).foregroundStyle(AssistantDesign.report).font(.caption)
                    }
                }
            }
            .navigationTitle("编辑场景")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(saving ? "保存中…" : "保存") {
                        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !cleanTitle.isEmpty else {
                            error = "请填写场景名称"
                            return
                        }
                        saving = true
                        error = nil
                        var updated = initial
                        updated.title = cleanTitle
                        updated.subtitle = subtitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : subtitle.trimmingCharacters(in: .whitespacesAndNewlines)
                        updated.icon = icon
                        updated.opensAttachment = opensAttachment
                        updated.prompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
                        updated.hidden = false
                        Task {
                            defer { saving = false }
                            do {
                                try await onSave(updated)
                                dismiss()
                            } catch {
                                self.error = "保存失败，请重试"
                            }
                        }
                    }
                    .disabled(saving)
                }
            }
        }
    }
}
