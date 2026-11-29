import HapiClient
import HapiProtocol
import SwiftUI

enum AssistantActiveDrawer: Equatable {
    case none
    case left
    case right
}

struct AssistantRootView: View {
    let session: HubSession
    @Environment(AppModel.self) private var app
    @Environment(\.scenePhase) private var scenePhase
    @State private var draft: AssistantWorkbenchModel
    @State private var history: SessionListModel
    @State private var library: AssistantLibraryModel
    @State private var activeCaseFiles: CaseFilesModel?
    @State private var selectedID: String?
    @State private var activeDrawer: AssistantActiveDrawer = .none
    @State private var drag: CGFloat = 0
    @State private var settingsOpen = false
    @State private var attachmentRequest = false
    @State private var focusRequest = false
    @State private var editing = false
    @State private var editingScenario: ClientQuickAction?
    @State private var studioBusy = false
    #if !targetEnvironment(macCatalyst)
    @State private var workbenchVoice: HoldToDictateController
    #endif

    init(
        session: HubSession,
        initialScene: AssistantScene? = nil,
        historyOpen: Bool = false,
        initialDraft: AssistantWorkbenchModel? = nil
    ) {
        self.session = session
        let initial = initialDraft ?? AssistantWorkbenchModel(session: session)
        initial.scene = initialScene
        _draft = State(initialValue: initial)
        _activeDrawer = State(initialValue: historyOpen ? .left : .none)
        _history = State(initialValue: SessionListModel(session: session))
        _library = State(initialValue: AssistantLibraryModel(api: session.api))
        #if !targetEnvironment(macCatalyst)
        _workbenchVoice = State(initialValue: HoldToDictateController(
            api: session.api,
            streamer: HubStreamingAsrClient(api: session.api),
            recorder: PCMStreamingAudioRecorder()
        ))
        #endif
    }

    private var needsAttention: Bool {
        history.rows.contains { $0.unread || $0.summary.thinking }
    }

    private var allQuickActions: [ClientQuickAction] {
        session.clientProfile?.quickActions ?? []
    }

    private var scenes: [AssistantScene] {
        allQuickActions.map { AssistantScene(action: $0) }.filter { !$0.isHidden }
    }

    private var brandTitle: String {
        let configured = session.clientProfile?.appTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        if AppBrand.isQiqiWork { return AppBrand.displayName }
        return (configured?.isEmpty == false ? configured : nil) ?? "琪琪工作"
    }

    private var currentCaseTitle: String {
        guard let selectedID else { return "本案" }
        return history.rows.first(where: { $0.id == selectedID })?.title ?? "本案"
    }

    var body: some View {
        @Bindable var app = app
        GeometryReader { geometry in
            let leftWidth = min(306, geometry.size.width * 0.82)
            let rightWidth = min(334, geometry.size.width * 0.86)
            let centerOffset: CGFloat = {
                switch activeDrawer {
                case .left:
                    return min(leftWidth, max(0, leftWidth + drag))
                case .right:
                    return max(-rightWidth, min(0, -rightWidth + drag))
                case .none:
                    return min(leftWidth, max(-rightWidth, drag))
                }
            }()
            let leftReveal = min(1, max(0, centerOffset / max(1, leftWidth)))
            let rightReveal = min(1, max(0, -centerOffset / max(1, rightWidth)))
            let anyReveal = max(leftReveal, rightReveal)

            ZStack(alignment: .leading) {
                AssistantDesign.background.ignoresSafeArea()

                // Pre-mounted Left History Drawer (-22% parallax)
                AssistantHistoryDrawer(
                    brandTitle: brandTitle,
                    model: history,
                    selectedID: selectedID,
                    onNew: { newInvestigation(false) },
                    select: { id in
                        selectSession(id)
                        closeDrawer()
                    },
                    settings: {
                        activeDrawer = .none
                        settingsOpen = true
                    }
                )
                .frame(width: leftWidth)
                .background(AssistantDesign.background)
                .overlay {
                    Color.black
                        .opacity(0.16 * (1 - leftReveal))
                        .ignoresSafeArea()
                        .allowsHitTesting(false)
                }
                .offset(x: -leftWidth * 0.22 * (1 - leftReveal))
                .opacity(leftReveal > 0.001 ? 1 : 0)
                .allowsHitTesting(activeDrawer == .left && drag == 0)
                .accessibilityHidden(activeDrawer != .left)
                .accessibilityIdentifier("assistant.history-drawer")

                // Pre-mounted Right Dossier / Library Drawer (+22% parallax, aligned trailing)
                HStack(spacing: 0) {
                    Spacer(minLength: 0)
                    rightDrawerContent
                        .frame(width: rightWidth)
                        .background(AssistantDesign.background)
                        .overlay {
                            Color.black
                                .opacity(0.16 * (1 - rightReveal))
                                .ignoresSafeArea()
                                .allowsHitTesting(false)
                        }
                        .offset(x: rightWidth * 0.22 * (1 - rightReveal))
                        .opacity(rightReveal > 0.001 ? 1 : 0)
                        .allowsHitTesting(activeDrawer == .right && drag == 0)
                        .accessibilityHidden(activeDrawer != .right)
                        .accessibilityIdentifier("assistant.right-drawer")
                }

                // Center stage pushes 1:1 with finger in BOTH directions
                NavigationStack {
                    ZStack {
                        workbench
                            .zIndex(0)
                        if let id = selectedID {
                            ChatView(
                                session: session,
                                sessionId: id,
                                sharedCaseFiles: activeCaseFiles?.sessionId == id ? activeCaseFiles : nil,
                                onNavigateToSession: { selectSession($0) },
                                onOpenParentSession: { selectSession($0) },
                                onAssistantHistory: { openDrawer(.left) },
                                onAssistantNew: newInvestigation,
                                onOpenCaseFiles: { openDrawer(.right) },
                                onOpenCaseZip: { mediaId in
                                    openDrawer(.right)
                                    Task { await activeCaseFiles?.openZip(mediaId: mediaId) }
                                },
                                onPromoteToScenario: {
                                    launchPromoteFromCase(
                                        caseTitle: currentCaseTitle,
                                        caseFiles: activeCaseFiles?.files ?? []
                                    )
                                }
                            )
                            .id(id)
                            .background(AssistantDesign.background)
                            .transition(.move(edge: .trailing))
                            .zIndex(1)
                        }
                    }
                    .animation(.spring(response: 0.28, dampingFraction: 0.9), value: selectedID)
                    .overlay(alignment: .top) {
                        if studioBusy {
                            HStack(spacing: 8) {
                                AssistantHeaderOrbitingRing(color: AssistantDesign.accent, lineWidth: 1.6)
                                    .frame(width: 13, height: 13)
                                Text("正在进入场景工坊…")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(AssistantDesign.ink)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .assistantGlass(Capsule())
                            .padding(.top, 56)
                            .transition(.move(edge: .top).combined(with: .opacity))
                        }
                    }
                    .animation(.spring(response: 0.24, dampingFraction: 0.86), value: studioBusy)
                    .toolbar(.hidden, for: .navigationBar)
                }
                .overlay(alignment: .leading) {
                    Rectangle()
                        .fill(AssistantDesign.border)
                        .frame(width: 0.5)
                        .opacity(leftReveal)
                        .ignoresSafeArea()
                        .allowsHitTesting(false)
                }
                .overlay(alignment: .trailing) {
                    Rectangle()
                        .fill(AssistantDesign.border)
                        .frame(width: 0.5)
                        .opacity(rightReveal)
                        .ignoresSafeArea()
                        .allowsHitTesting(false)
                }
                .overlay {
                    if anyReveal > 0.001 {
                        Color.black.opacity(0.14 * anyReveal)
                            .ignoresSafeArea()
                            .contentShape(Rectangle())
                            .onTapGesture { closeDrawer() }
                            .allowsHitTesting(activeDrawer != .none)
                            .accessibilityLabel(activeDrawer == .left ? "关闭历史调查" : "关闭资料抽屉")
                    }
                }
                .offset(x: centerOffset)
            }
            .background {
                AssistantDrawerPanInstaller(
                    activeDrawer: activeDrawer,
                    leftWidth: leftWidth,
                    rightWidth: rightWidth,
                    isVoiceActive: isWorkbenchVoiceActive,
                    isRightZipOpen: selectedID != nil && activeCaseFiles?.activeZip != nil,
                    onBegan: {
                        dismissKeyboard()
                    },
                    onChanged: { translationX in
                        drag = translationX
                    },
                    onPopRightZip: {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                            activeCaseFiles?.activeZip = nil
                            drag = 0
                        }
                    },
                    onEnded: { nextDrawer in
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.86)) {
                            activeDrawer = nextDrawer
                            drag = 0
                        }
                        if nextDrawer == .right {
                            Task {
                                if let cf = activeCaseFiles { await cf.refresh() }
                                else { await library.refresh() }
                            }
                        }
                    }
                )
            }
            #if !targetEnvironment(macCatalyst)
            .overlay {
                if selectedID == nil {
                    WeChatVoiceOverlayHost(controller: workbenchVoice)
                }
            }
            #endif
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !app.pendingIncomingFiles.isEmpty {
                incomingFilesCard(files: app.pendingIncomingFiles)
            }
        }
        .environment(\.isAssistantMode, true)
        .environment(\.sceneDraftSaveHandler, SceneDraftSaveHandler(
            save: { sceneDraft in
                try await upsertScenario(sceneDraft.toQuickAction())
            },
            edit: { sceneDraft in
                editingScenario = sceneDraft.toQuickAction()
            }
        ))
        .tint(AssistantDesign.accent)
        .task {
            await history.refresh()
            await library.refresh()
        }
        .onChange(of: selectedID, initial: true) { _, newId in
            if let newId {
                if activeCaseFiles?.sessionId != newId {
                    activeCaseFiles = CaseFilesModel(api: session.api, sessionId: newId)
                }
            } else {
                activeCaseFiles = nil
            }
        }
        .onChange(of: session.sessionStore.sessions, initial: true) { _, sessions in
            PushCoordinator.shared.observeSessionsForLocalNotifications(
                sessions,
                openSessionId: selectedID,
                scenePhase: scenePhase
            )
        }
        .onChange(of: app.pendingOpenSessionId, initial: true) { _, id in
            if let id {
                selectSession(id)
                activeDrawer = .none
                app.pendingOpenSessionId = nil
            }
        }
        .onChange(of: session.sessionRemoval) { _, value in
            if value?.sessionId == selectedID { newInvestigation(false) }
        }
        .sheet(isPresented: $settingsOpen) { SettingsView(session: session).macSheetSizing() }
        .sheet(isPresented: $app.showAddHub) { PairingFlowView(context: .addHub).macSheetSizing() }
        .sheet(item: $editingScenario) { item in
            ScenarioEditorSheet(initial: item) { updated in
                try await upsertScenario(updated)
            }
        }
    }

    @ViewBuilder
    private var rightDrawerContent: some View {
        if let cf = activeCaseFiles, selectedID != nil {
            CaseFilesView(
                model: cf,
                title: currentCaseTitle,
                isDrawer: true,
                onQuoteFile: { fileName in
                    closeDrawer()
                    NotificationCenter.default.post(name: .assistantQuoteFile, object: fileName)
                },
                onAddFiles: {
                    closeDrawer()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) {
                        NotificationCenter.default.post(name: .assistantRequestAddFiles, object: nil)
                    }
                },
                onPromoteToScenario: {
                    closeDrawer()
                    launchPromoteFromCase(
                        caseTitle: currentCaseTitle,
                        caseFiles: cf.files
                    )
                }
            )
            .id(cf.sessionId)
        } else {
            AssistantLibraryDrawer(
                model: library,
                scenarios: scenes,
                onOpenSession: { sid in
                    selectSession(sid)
                    closeDrawer()
                },
                onUseReferenceInStudio: { doc in
                    closeDrawer()
                    enterLocalSceneStudio(.createNew(referenceDoc: doc))
                }
            )
        }
    }

    // MARK: - Workbench (MyDots calm rhythm + instant 0ms Scene Studio mode)

    private var workbench: some View {
        VStack(spacing: 0) {
            workbenchHeader

            if let studio = draft.studioDraft {
                studioWorkbenchBody(studio)
            } else if !editing {
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(AssistantDesign.calmDateCaption) · \(brandTitle)")
                        .font(.system(size: 13, weight: .medium, design: .rounded))
                        .foregroundStyle(AssistantDesign.inkMuted)
                    Text(AssistantDesign.greeting)
                        .font(.system(size: 32, weight: .bold, design: .rounded))
                        .foregroundStyle(AssistantDesign.ink)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 22)
                .padding(.top, 20)
                .transition(.opacity.combined(with: .move(edge: .top)))

                Spacer(minLength: 20)

                ScrollView(showsIndicators: false) {
                    AssistantScenarioGrid(
                        scenes: scenes,
                        selectedScene: draft.scene,
                        select: handleSceneSelection,
                        onCreateCustom: {
                            enterLocalSceneStudio(.createNew(referenceDoc: nil))
                        },
                        onOptimizeScene: { scene in
                            enterLocalSceneStudio(.optimize(scene: scene))
                        },
                        onEditScene: { scene in
                            editingScenario = scene.action
                        },
                        onHideScene: { scene in
                            Task { try? await hideScenario(scene.id) }
                        },
                        onDeleteScene: { scene in
                            Task { try? await deleteScenario(scene.id) }
                        },
                        onResetDefaults: {
                            Task { try? await resetScenarios() }
                        }
                    )
                    .padding(.horizontal, 18)
                    .padding(.bottom, 14)
                    .disabled(draft.sending || draft.allocatedSessionID != nil || studioBusy)
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(maxHeight: 330)
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            } else {
                VStack(spacing: 0) {
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture(perform: dismissKeyboard)

                    if !scenes.isEmpty, draft.allocatedSessionID == nil {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(scenes) { scene in
                                    let active = draft.scene?.id == scene.id
                                    Button {
                                        withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                                            draft.scene = active ? nil : scene
                                        }
                                        if !active, scene.opensAttachment {
                                            attachmentRequest.toggle()
                                        }
                                    } label: {
                                        HStack(spacing: 5.5) {
                                            Image(systemName: scene.icon).font(.system(size: 11, weight: .semibold))
                                            Text(scene.title).font(.caption.weight(.medium))
                                        }
                                        .foregroundStyle(active ? .white : scene.color)
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 8)
                                        .background(active ? scene.color : AssistantDesign.surface, in: Capsule())
                                        .overlay(Capsule().strokeBorder(active ? .clear : AssistantDesign.border, lineWidth: 0.5))
                                    }
                                    .buttonStyle(AssistantPressStyle(scale: 0.96))
                                }
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 8)
                        }
                        .transition(.opacity.combined(with: .move(edge: .bottom)))
                    }
                }
            }
        }
        .animation(.spring(response: 0.28, dampingFraction: 0.86), value: editing)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(AssistantDesign.background)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 6) {
                if draft.sending {
                    HStack(spacing: 7) {
                        AssistantHeaderOrbitingRing(color: AssistantDesign.accent, lineWidth: 1.5)
                            .frame(width: 12, height: 12)
                        Text(draft.studioDraft != nil ? "正在启动场景工坊…" : "正在启动调查…")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(AssistantDesign.accent)
                    }
                    .padding(.horizontal, 13)
                    .padding(.vertical, 6)
                    .background(AssistantDesign.accentSoft, in: Capsule())
                    .overlay(Capsule().strokeBorder(AssistantDesign.accentBorder, lineWidth: 0.5))
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
                Group {
                    #if targetEnvironment(macCatalyst)
                    AssistantDraftComposer(
                        draft: draft,
                        attachmentRequest: attachmentRequest,
                        focusRequest: focusRequest,
                        onToggleCodex: { newInvestigation(!draft.useCodex) },
                        focusChanged: { isFocused in
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                                editing = isFocused
                            }
                        }
                    ) {
                        submitWorkbenchDraft()
                    }
                    #else
                    AssistantDraftComposer(
                        draft: draft,
                        voice: workbenchVoice,
                        attachmentRequest: attachmentRequest,
                        focusRequest: focusRequest,
                        onToggleCodex: { newInvestigation(!draft.useCodex) },
                        focusChanged: { isFocused in
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                                editing = isFocused
                            }
                        }
                    ) {
                        submitWorkbenchDraft()
                    }
                    #endif
                }
            }
            .animation(.spring(response: 0.24, dampingFraction: 0.86), value: draft.sending)
            .padding(.top, 6)
            .background(alignment: .bottom) {
                LinearGradient(
                    colors: [AssistantDesign.background.opacity(0), AssistantDesign.background],
                    startPoint: .top,
                    endPoint: .center
                )
                .ignoresSafeArea(edges: .bottom)
                .allowsHitTesting(false)
            }
        }
        .accessibilityIdentifier("assistant.workbench")
    }

    @ViewBuilder
    private func studioWorkbenchBody(_ studio: SceneStudioDraft) -> some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Image(systemName: "sparkle")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(AssistantDesign.accent)
                            .frame(width: 30, height: 30)
                            .background(AssistantDesign.accentSoft, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        Text(studio.welcomeTitle)
                            .font(.system(size: 18, weight: .bold))
                            .foregroundStyle(AssistantDesign.ink)
                    }
                    Text(studio.welcomeMessage)
                        .font(.subheadline)
                        .foregroundStyle(AssistantDesign.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .lineSpacing(3)

                    if let doc = studio.referenceDoc {
                        HStack(spacing: 8) {
                            FileTypeBadge(name: doc.fileName, compact: true)
                            Text(doc.fileName)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(AssistantDesign.ink)
                                .lineLimit(1)
                            Spacer(minLength: 4)
                            Text("已关联")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(AssistantDesign.accent)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(AssistantDesign.background, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .strokeBorder(AssistantDesign.border, lineWidth: 0.5)
                        )
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .assistantSurface(radius: 18)

                // Instant starter chips
                FlowChipRow(chips: studio.starterChips) { chip in
                    if chip.openAttachment {
                        attachmentRequest.toggle()
                    } else if let prefill = chip.prefill {
                        draft.text = prefill
                        if studio.referenceDoc != nil && prefill.contains("请仔细阅读这份参考底稿") {
                            submitWorkbenchDraft()
                        } else {
                            focusRequest.toggle()
                        }
                    }
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 18)
            .padding(.bottom, 16)
        }
        .scrollDismissesKeyboard(.interactively)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .transition(.opacity.combined(with: .move(edge: .bottom)))
    }

    private var isWorkbenchVoiceActive: Bool {
        #if !targetEnvironment(macCatalyst)
        return workbenchVoice.phase.isOverlayActive
        #else
        return false
        #endif
    }

    private func openDrawer(_ drawer: AssistantActiveDrawer) {
        dismissKeyboard()
        withAnimation(.spring(response: 0.3, dampingFraction: 0.86)) {
            activeDrawer = drawer
            drag = 0
        }
        if drawer == .right {
            Task {
                if let cf = activeCaseFiles { await cf.refresh() }
                else { await library.refresh() }
            }
        }
    }

    private func closeDrawer() {
        withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
            activeDrawer = .none
            drag = 0
        }
    }

    private func selectSession(_ id: String) {
        if activeCaseFiles?.sessionId != id {
            activeCaseFiles = CaseFilesModel(api: session.api, sessionId: id)
        }
        selectedID = id
    }

    private func submitWorkbenchDraft() {
        Task {
            let pending = draft
            if let id = await pending.send() {
                if selectedID == nil {
                    selectSession(id)
                }
                if draft === pending { draft = AssistantWorkbenchModel(session: session) }
                await history.refresh()
            }
        }
    }

    /// 0ms instant transition into local Scene Studio draft mode (zero network wait).
    private func enterLocalSceneStudio(_ mode: SceneStudioDraft) {
        dismissKeyboard()
        withAnimation(.spring(response: 0.26, dampingFraction: 0.88)) {
            selectedID = nil
            activeDrawer = .none
            editing = false
            let next = AssistantWorkbenchModel(session: session)
            next.studioDraft = mode
            draft = next
        }
    }

    /// Auto-launches a Scene Studio session specifically for promoting a finished case into a reusable scenario.
    private func launchPromoteFromCase(caseTitle: String, caseFiles: [CaseFile]) {
        guard !studioBusy else { return }
        studioBusy = true
        draft.error = nil
        Task {
            defer { studioBusy = false }
            do {
                let id = try await session.spawnAssistantSession(agent: nil, preset: draft.preset)
                let title = "场景工坊 · \(String(caseTitle.prefix(14)))"
                try? await session.api.renameSession(id: id, name: title, titleLocked: true, tags: ["场景工坊"])
                try await session.api.sendMessage(
                    sessionId: id,
                    text: SceneStudioPrompts.promoteFromCase(caseTitle: caseTitle, caseFiles: caseFiles),
                    localId: UUID().uuidString,
                    attachments: nil
                )
                selectSession(id)
                await history.refresh()
            } catch {
                draft.error = "场景工坊暂时无法启动，请稍后重试"
            }
        }
    }

    private func upsertScenario(_ action: ClientQuickAction) async throws {
        var list = allQuickActions
        if let idx = list.firstIndex(where: { $0.id == action.id }) {
            list[idx] = action
        } else {
            list.append(action)
        }
        _ = try await session.api.saveLibraryScenarios(list)
        await session.refreshClientProfile()
    }

    private func hideScenario(_ id: String) async throws {
        var list = allQuickActions
        if let idx = list.firstIndex(where: { $0.id == id }) {
            list[idx].hidden = true
            _ = try await session.api.saveLibraryScenarios(list)
            await session.refreshClientProfile()
        }
    }

    private func deleteScenario(_ id: String) async throws {
        let list = allQuickActions.filter { $0.id != id }
        _ = try await session.api.saveLibraryScenarios(list)
        await session.refreshClientProfile()
    }

    private func resetScenarios() async throws {
        _ = try await session.api.resetLibraryScenarios()
        await session.refreshClientProfile()
    }

    private var workbenchHeader: some View {
        ZStack {
            HStack(spacing: 8) {
                if draft.studioDraft != nil {
                    Button {
                        dismissKeyboard()
                        withAnimation(.spring(response: 0.26, dampingFraction: 0.88)) {
                            draft = AssistantWorkbenchModel(session: session)
                        }
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(AssistantDesign.ink)
                            .frame(width: 44, height: 44)
                            .assistantGlass(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("返回工作台")
                } else {
                    Button {
                        openDrawer(.left)
                    } label: {
                        AssistantMenuIcon()
                            .frame(width: 44, height: 44)
                            .assistantGlass(Circle())
                            .overlay(alignment: .topTrailing) {
                                if needsAttention {
                                    Circle()
                                        .fill(AssistantDesign.accent)
                                        .frame(width: 8, height: 8)
                                        .overlay(Circle().stroke(AssistantDesign.background, lineWidth: 1.5))
                                        .offset(x: -4, y: 5)
                                }
                            }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("历史调查")
                }

                Spacer(minLength: 8)

                HStack(spacing: 7) {
                    if draft.studioDraft == nil && (!draft.text.isEmpty || !draft.files.isEmpty || draft.scene != nil || draft.useCodex) {
                        Button {
                            dismissKeyboard()
                            newInvestigation(false)
                        } label: {
                            Image(systemName: "arrow.counterclockwise")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(AssistantDesign.inkSecondary)
                                .frame(width: 44, height: 44)
                                .assistantGlass(Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("清空当前草稿")
                        .transition(.opacity.combined(with: .scale(scale: 0.9)))
                    }

                    // Right Glass Library Button mirrors Swipe-Left gesture
                    Button {
                        openDrawer(.right)
                    } label: {
                        Image(systemName: "folder")
                            .font(.system(size: 16, weight: .medium))
                            .foregroundStyle(AssistantDesign.ink)
                            .frame(width: 44, height: 44)
                            .assistantGlass(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("我的资料库")
                }
            }

            if let studio = draft.studioDraft {
                VStack(spacing: 2) {
                    Text(studio.navTitle)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(AssistantDesign.ink)
                        .lineLimit(1)
                    HStack(spacing: 3.5) {
                        Image(systemName: "sparkle").font(.system(size: 9, weight: .semibold))
                        Text("创造模式").font(.system(size: 10.5, weight: .semibold))
                    }
                    .foregroundStyle(AssistantDesign.accent)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 1.5)
                    .background(AssistantDesign.accentSoft, in: Capsule())
                }
                .padding(.horizontal, 56)
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 4)
        .padding(.bottom, 6)
        .animation(.spring(response: 0.25, dampingFraction: 0.85), value: draft.studioDraft != nil)
        .animation(.spring(response: 0.25, dampingFraction: 0.85), value: draft.text.isEmpty && draft.files.isEmpty && draft.scene == nil && !draft.useCodex)
    }

    private func incomingFilesCard(files: [PreparedAttachment]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                AssistantIcon(symbol: "tray.and.arrow.down.fill", color: AssistantDesign.accent, size: 32)
                VStack(alignment: .leading, spacing: 2) {
                    Text("收到 \(files.count) 份资料")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(AssistantDesign.ink)
                    Text(files.map(\.filename).joined(separator: " · "))
                        .font(.caption)
                        .foregroundStyle(AssistantDesign.inkMuted)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                Button { app.pendingIncomingFiles = [] } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(AssistantDesign.inkMuted)
                        .frame(width: 28, height: 28)
                        .background(AssistantDesign.surfaceMuted, in: Circle())
                }
                .buttonStyle(.plain)
            }
            HStack(spacing: 8) {
                Button {
                    let incoming = app.pendingIncomingFiles
                    newInvestigation(false)
                    for file in incoming { draft.add(.ready(file)) }
                    app.pendingIncomingFiles = []
                } label: {
                    Text("新建尽调送审")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity, minHeight: 40)
                        .background(AssistantDesign.accentGradient, in: Capsule())
                }
                .buttonStyle(AssistantPressStyle())
                if selectedID != nil {
                    Button {
                        NotificationCenter.default.post(name: .assistantImportFiles, object: app.pendingIncomingFiles)
                        app.pendingIncomingFiles = []
                    } label: {
                        Text("补传到当前案")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(AssistantDesign.ink)
                            .frame(maxWidth: .infinity, minHeight: 40)
                            .background(AssistantDesign.surfaceMuted, in: Capsule())
                    }
                    .buttonStyle(AssistantPressStyle())
                }
            }
        }
        .padding(16)
        .background { AssistantComposerCardSurface(cornerRadius: 22) }
        .padding(.horizontal, 14)
        .padding(.bottom, 8)
    }

    private func handleSceneSelection(_ scene: AssistantScene) {
        withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
            if draft.scene?.id == scene.id {
                draft.scene = nil
                return
            }
            draft.scene = scene
        }
        if scene.opensAttachment {
            attachmentRequest.toggle()
        } else {
            focusRequest.toggle()
        }
    }

    private func dismissKeyboard() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }

    private func newInvestigation(_ codex: Bool) {
        guard !draft.sending else { return }
        selectedID = nil
        activeDrawer = .none
        editing = false
        draft = AssistantWorkbenchModel(session: session, useCodex: codex)
    }
}

// MARK: - MyDots-style Bottom-Weighted History Drawer

struct AssistantHistoryDrawer: View {
    var brandTitle: String = "琪琪工作"
    @Bindable var model: SessionListModel
    var selectedID: String? = nil
    var onNew: () -> Void = {}
    let select: (String) -> Void
    let settings: () -> Void
    @State private var isSearching = false
    @State private var tag: String?
    @FocusState private var searchFocused: Bool

    private var filteredRows: [SessionRowUI] {
        model.rows.filter { tag == nil || $0.tags.contains(tag!) }
    }

    private var displayedRows: [SessionRowUI] {
        isSearching ? filteredRows : Array(filteredRows.reversed())
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Text(brandTitle)
                    .font(.system(size: 24, weight: .bold))
                    .foregroundStyle(AssistantDesign.ink)
                Spacer()
                Button {
                    withAnimation(.easeOut(duration: 0.18)) {
                        isSearching.toggle()
                        if !isSearching {
                            model.searchQuery = ""
                            searchFocused = false
                        } else {
                            searchFocused = true
                        }
                    }
                } label: {
                    Image(systemName: isSearching ? "xmark" : "magnifyingglass")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(AssistantDesign.ink)
                        .frame(width: 42, height: 42)
                        .assistantGlass(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("搜索调查")
            }
            .padding(.horizontal, 20)
            .padding(.top, 10)
            .padding(.bottom, 10)

            if isSearching {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 14))
                        .foregroundStyle(AssistantDesign.inkMuted)
                    TextField("搜索案件、主体或标签", text: $model.searchQuery)
                        .focused($searchFocused)
                        .font(.system(size: 15))
                        .foregroundStyle(AssistantDesign.ink)
                    if !model.searchQuery.isEmpty {
                        Button { model.searchQuery = "" } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 14))
                                .foregroundStyle(AssistantDesign.inkMuted)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 11)
                .frame(height: 36)
                .background(AssistantDesign.surfaceMuted, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .padding(.horizontal, 16)
                .padding(.bottom, 8)
            }

            if !model.availableTags.isEmpty || model.showArchivedSessions {
                HStack(spacing: 6) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            filterChip(title: "全部", active: tag == nil) { tag = nil }
                            ForEach(model.availableTags.sorted(), id: \.self) { value in
                                filterChip(title: value, active: tag == value) {
                                    tag = tag == value ? nil : value
                                }
                            }
                        }
                    }
                    Button {
                        withAnimation(.snappy) { model.setShowArchivedSessions(!model.showArchivedSessions) }
                    } label: {
                        Image(systemName: model.showArchivedSessions ? "archivebox.fill" : "archivebox")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(model.showArchivedSessions ? AssistantDesign.accent : AssistantDesign.inkMuted)
                            .frame(width: 30, height: 28)
                            .background(
                                model.showArchivedSessions ? AssistantDesign.accentSoft : AssistantDesign.surfaceMuted,
                                in: Capsule()
                            )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("显示已归档调查")
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 8)
            }

            Rectangle()
                .fill(AssistantDesign.border)
                .frame(height: 0.5)
                .padding(.horizontal, 20)
                .padding(.bottom, 6)

            GeometryReader { geo in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        if displayedRows.isEmpty {
                            Text(model.searchQuery.isEmpty ? "还没有调查记录" : "未找到匹配案件")
                                .font(.system(size: 14))
                                .foregroundStyle(AssistantDesign.inkMuted)
                                .padding(.horizontal, 20)
                                .padding(.vertical, 14)
                        }
                        ForEach(displayedRows) { row in
                            Button { select(row.id) } label: {
                                AssistantHistoryRow(row: row, isCurrent: row.id == selectedID)
                            }
                            .buttonStyle(.plain)
                            .padding(.horizontal, 8)
                        }
                    }
                    .padding(.vertical, 4)
                    .frame(
                        maxWidth: .infinity,
                        minHeight: max(0, geo.size.height),
                        alignment: isSearching ? .top : .bottom
                    )
                }
                .defaultScrollAnchor(isSearching ? .top : .bottom)
                .id(isSearching)
                .refreshable { await model.refresh() }
            }
            .frame(maxHeight: .infinity)

            Rectangle()
                .fill(AssistantDesign.border)
                .frame(height: 0.5)
                .padding(.horizontal, 20)
                .padding(.vertical, 10)

            HStack(spacing: 12) {
                Button(action: onNew) {
                    HStack(spacing: 8) {
                        Image(systemName: "square.and.pencil")
                            .font(.system(size: 16, weight: .semibold))
                        Text("新调查")
                            .font(.system(size: 16, weight: .semibold))
                    }
                    .foregroundStyle(AssistantDesign.background)
                    .padding(.horizontal, 22)
                    .frame(height: 48)
                    .background(AssistantDesign.ink, in: Capsule())
                }
                .buttonStyle(AssistantPressStyle(scale: 0.96))
                .accessibilityLabel("新建调查")

                Spacer()

                Button(action: settings) {
                    Image(systemName: "gearshape")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(AssistantDesign.ink)
                        .frame(width: 48, height: 48)
                        .assistantGlass(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("设置")
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 10)
        }
    }

    private func filterChip(title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button {
            withAnimation(.snappy(duration: 0.2)) { action() }
        } label: {
            Text(title)
                .font(.caption.weight(active ? .semibold : .medium))
                .foregroundStyle(active ? AssistantDesign.inkOnSolid : AssistantDesign.inkSecondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(active ? AssistantDesign.ink : AssistantDesign.surfaceMuted, in: Capsule())
        }
        .buttonStyle(.plain)
    }
}

struct AssistantHistoryRow: View {
    let row: SessionRowUI
    var isCurrent: Bool = false

    private var risk: Bool {
        row.tags.contains { $0.contains("风险") || $0.contains("制裁") }
    }

    var body: some View {
        let status = AssistantHistoryPresentation.status(row.summary)
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    if row.unread {
                        Circle()
                            .fill(AssistantDesign.accent)
                            .frame(width: 6, height: 6)
                    }
                    Text(row.title)
                        .font(.system(size: 15.5, weight: isCurrent || row.unread ? .semibold : .regular))
                        .foregroundStyle(isCurrent ? AssistantDesign.ink : AssistantDesign.inkSecondary)
                        .lineLimit(1)
                }
                HStack(spacing: 6) {
                    if let firstTag = row.tags.first {
                        let firstIsRisk = firstTag.contains("风险") || firstTag.contains("制裁")
                        Text(firstTag)
                            .foregroundStyle(firstIsRisk ? AssistantDesign.risk : AssistantDesign.inkMuted)
                    }
                    if row.tags.count > 1, risk {
                        Text("· 高风险").foregroundStyle(AssistantDesign.risk)
                    }
                    Text(AssistantDesign.age(row.summary.updatedAt))
                        .foregroundStyle(AssistantDesign.inkMuted.opacity(0.85))
                }
                .font(.caption2)
                .lineLimit(1)
            }

            Spacer(minLength: 4)

            if status == "调查中" {
                HStack(spacing: 4) {
                    AssistantHeaderOrbitingRing(color: AssistantDesign.accent, lineWidth: 1.4)
                        .frame(width: 9, height: 9)
                    Text("调查中")
                        .font(.system(size: 11, weight: .semibold))
                }
                .foregroundStyle(AssistantDesign.accent)
                .padding(.horizontal, 8)
                .padding(.vertical, 3.5)
                .background(AssistantDesign.accentSoft, in: Capsule())
            } else if status == "待回复" {
                Text("待回复")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(AssistantDesign.risk)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3.5)
                    .background(AssistantDesign.risk.opacity(0.14), in: Capsule())
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(isCurrent ? AssistantDesign.surfaceMuted : .clear, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .contentShape(Rectangle())
    }
}

// MARK: - Bidirectional Full-Screen UIKit Drawer Pan Gesture (Left History <-> Center <-> Right Dossier/Library)

private struct AssistantDrawerPanInstaller: UIViewRepresentable {
    let activeDrawer: AssistantActiveDrawer
    let leftWidth: CGFloat
    let rightWidth: CGFloat
    let isVoiceActive: Bool
    let isRightZipOpen: Bool
    let onBegan: () -> Void
    let onChanged: (CGFloat) -> Void
    let onPopRightZip: () -> Void
    let onEnded: (AssistantActiveDrawer) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIView(context: Context) -> AnchorView {
        let view = AnchorView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        view.onWindowChange = { [weak coordinator = context.coordinator] anchor in
            coordinator?.attach(from: anchor)
        }
        return view
    }

    func updateUIView(_ uiView: AnchorView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.attach(from: uiView)
    }

    static func dismantleUIView(_ uiView: AnchorView, coordinator: Coordinator) {
        coordinator.detach()
    }

    final class AnchorView: UIView {
        var onWindowChange: ((AnchorView) -> Void)?
        override func didMoveToWindow() {
            super.didMoveToWindow()
            onWindowChange?(self)
        }
    }

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var parent: AssistantDrawerPanInstaller
        private weak var hostView: UIView?
        private weak var lastHorizontalScrollView: UIScrollView?
        #if !targetEnvironment(macCatalyst)
        private weak var lastHoldOverlay: ComposerTextView.HoldOrTapOverlayView?
        private weak var lastVoiceSurface: VoicePrimaryTouchSurface.TouchView?
        #endif
        private lazy var pan: UIPanGestureRecognizer = {
            let gr = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
            gr.delegate = self
            gr.cancelsTouchesInView = true
            gr.maximumNumberOfTouches = 1
            return gr
        }()

        init(parent: AssistantDrawerPanInstaller) {
            self.parent = parent
        }

        func attach(from anchor: UIView) {
            var target: UIView? = anchor.superview
            while let next = target?.superview, !(next is UIWindow) {
                target = next
            }
            guard let target, target !== hostView else { return }
            detach()
            target.addGestureRecognizer(pan)
            hostView = target
        }

        func detach() {
            if let hostView {
                hostView.removeGestureRecognizer(pan)
            }
            hostView = nil
        }

        @objc private func handlePan(_ gr: UIPanGestureRecognizer) {
            guard let view = hostView else { return }
            let tx = gr.translation(in: view).x
            switch gr.state {
            case .began:
                parent.onBegan()
                if !(parent.activeDrawer == .right && parent.isRightZipOpen) {
                    parent.onChanged(tx)
                }
            case .changed:
                if !(parent.activeDrawer == .right && parent.isRightZipOpen) {
                    parent.onChanged(tx)
                }
            case .ended:
                let vx = gr.velocity(in: view).x
                let projected = tx + vx * 0.18
                switch parent.activeDrawer {
                case .left:
                    let threshold = parent.leftWidth * 0.34
                    let close = tx < -56 || (projected < -threshold && tx < -8) || (vx < -420 && tx < -4)
                    parent.onEnded(close ? .none : .left)
                case .right:
                    let threshold = parent.rightWidth * 0.34
                    let swipeRight = tx > 56 || (projected > threshold && tx > 8) || (vx > 420 && tx > 4)
                    if swipeRight && parent.isRightZipOpen {
                        parent.onPopRightZip()
                    } else {
                        parent.onEnded(swipeRight ? .none : .right)
                    }
                case .none:
                    let leftThreshold = parent.leftWidth * 0.32
                    let rightThreshold = parent.rightWidth * 0.32
                    if tx > 56 || (projected > leftThreshold && tx > 8) || (vx > 420 && tx > 4) {
                        parent.onEnded(.left)
                    } else if tx < -56 || (projected < -rightThreshold && tx < -8) || (vx < -420 && tx < -4) {
                        parent.onEnded(.right)
                    } else {
                        parent.onEnded(.none)
                    }
                }
            case .cancelled, .failed:
                parent.onEnded(parent.activeDrawer)
            default:
                break
            }
        }

        private func hasPresentedModal(in window: UIWindow?) -> Bool {
            var vc = window?.rootViewController
            while let cur = vc {
                if cur.presentedViewController != nil { return true }
                vc = cur.children.first
            }
            return false
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard !parent.isVoiceActive, let hostView, !hasPresentedModal(in: hostView.window) else { return false }
            lastHorizontalScrollView = nil
            #if !targetEnvironment(macCatalyst)
            lastHoldOverlay = nil
            lastVoiceSurface = nil
            #endif
            var cur: UIView? = touch.view
            while let v = cur {
                #if !targetEnvironment(macCatalyst)
                if let hold = v as? ComposerTextView.HoldOrTapOverlayView {
                    lastHoldOverlay = hold
                }
                if let voice = v as? VoicePrimaryTouchSurface.TouchView {
                    lastVoiceSurface = voice
                }
                #endif
                if lastHorizontalScrollView == nil,
                   let sv = v as? UIScrollView,
                   sv.isScrollEnabled,
                   sv.contentSize.width > sv.bounds.width + 1
                {
                    lastHorizontalScrollView = sv
                }
                if (v is UITextField || v is UITextView) && v.isFirstResponder {
                    return false
                }
                if v is UISlider || v is UISwitch {
                    return false
                }
                if v === hostView { break }
                cur = v.superview
            }
            return true
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard gestureRecognizer === pan,
                  !parent.isVoiceActive,
                  let hostView,
                  !hasPresentedModal(in: hostView.window)
            else { return false }
            #if !targetEnvironment(macCatalyst)
            if lastHoldOverlay?.didEngageHold == true || lastVoiceSurface?.didEngageHold == true {
                return false
            }
            #endif
            let t = pan.translation(in: hostView)
            let v = pan.velocity(in: hostView)
            let ax = abs(t.x)
            let ay = abs(t.y)
            let dx = (ax + ay > 2) ? t.x : v.x
            switch parent.activeDrawer {
            case .left:
                if dx >= 0 { return false }
            case .right:
                if dx <= 0 { return false }
            case .none:
                if dx == 0 { return false }
            }
            let isHorizontal = (ax + ay > 2) ? (ax > ay * 1.15) : (abs(v.x) > abs(v.y) * 1.15)
            guard isHorizontal else { return false }

            if let hsv = lastHorizontalScrollView {
                let minX = -hsv.adjustedContentInset.left
                let maxX = max(minX, hsv.contentSize.width - hsv.bounds.width + hsv.adjustedContentInset.right)
                if dx > 0 && hsv.contentOffset.x > minX + 2 { return false }
                if dx < 0 && hsv.contentOffset.x < maxX - 2 { return false }
            }
            return true
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            guard gestureRecognizer === pan else { return false }
            return otherGestureRecognizer is UIPanGestureRecognizer && otherGestureRecognizer.view is UIScrollView
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            guard gestureRecognizer === pan else { return false }
            #if !targetEnvironment(macCatalyst)
            if otherGestureRecognizer is ComposerTextView.ExclusiveTouchHoldRecognizer {
                return otherGestureRecognizer.state == .possible
            }
            #endif
            if otherGestureRecognizer is UIPanGestureRecognizer && otherGestureRecognizer.view is UIScrollView {
                return false
            }
            return true
        }
    }
}
