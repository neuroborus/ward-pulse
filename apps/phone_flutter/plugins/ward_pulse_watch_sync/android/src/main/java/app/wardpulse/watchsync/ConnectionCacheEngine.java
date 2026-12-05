package app.wardpulse.watchsync;

import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.security.GeneralSecurityException;
import java.util.ArrayDeque;
import java.util.Arrays;
import java.util.Collections;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.HashSet;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Objects;
import java.util.Set;
import java.util.UUID;
import java.util.function.BooleanSupplier;
import java.util.function.Consumer;
import java.util.function.LongFunction;
import java.util.function.LongSupplier;
import java.util.function.Supplier;
import javax.crypto.Mac;
import javax.crypto.spec.SecretKeySpec;

/** Process-wide credential leases and durable snapshot CAS; no credential values enter Java. */
public final class ConnectionCacheEngine {
    public interface Backend {
        Map<String, String> read();
        boolean commit(Map<String, String> values);
    }
    // Lifecycle namespaces, independent of adapter and phone route registration.
    private static final Set<String> CONNECTIONS = new HashSet<>(Arrays.asList(
        "openai.plan", "openai.platform", "anthropic.plan", "anthropic.platform", "cursor.plan", "cursor.platform",
        "openrouter.plan", "openrouter.platform", "google.gemini-apps.plan", "google.antigravity.plan",
        "google.gemini-api.platform", "deepseek.plan", "deepseek.platform"));
    private static final List<String> NOTICE_KEYS = Arrays.asList("committedConnection", "rejectionEvent", "rejectionDismissed");
    private static final List<String> SNAPSHOT_KEYS = Arrays.asList(
        "snapshot", "snapshotAt", "snapshotVersion", "snapshotTimeUnit", "snapshotEra", "snapshotClockAt",
        "snapshotWriteId", "snapshotStale");
    private final Backend backend;
    private final LongSupplier clock;
    private final Map<String, Lease> leases = new HashMap<>();
    private final Map<String, Lease> recoveryCleanups = new HashMap<>();
    private final Map<String, ArrayDeque<Pending>> queues = new HashMap<>();
    private final Set<String> fenced = new HashSet<>();
    private final Map<String, String> pairedSelectionFailures = new HashMap<>();
    private final Map<String, Map<String, String>> selectionReadExclusions = new HashMap<>();
    private final Map<String, Map<String, String>> failedCommitPriorState = new HashMap<>();
    private final Set<String> abandonedSlots = new HashSet<>();
    private final Map<String, FetchLease> fetches = new HashMap<>();
    private final Map<String, ArrayDeque<FetchPending>> fetchQueues = new HashMap<>();
    private final Map<String, ClockOrder> clockOrders = new HashMap<>();
    private final Map<String, String> unpersistedStaleRows = new HashMap<>();
    private final Mac stampMac = newStampMac();
    private static final List<String> MODES = Arrays.asList("live", "demo", "mock");
    private final Backend modeBackend;
    private final boolean mockAllowed;
    private Map<String, String> confirmedModeRecord;
    private final ArrayDeque<ModeImport> modeImports = new ArrayDeque<>();
    private ModeImport activeModeImport;
    private final Map<String, ModeLease> modeLeases = new HashMap<>();
    private final ArrayDeque<ModeSwitch> modeSwitches = new ArrayDeque<>();
    private final ArrayDeque<ModeAdmission> modeAdmissions = new ArrayDeque<>();
    private boolean unresolvedModeEffect;
    // A failed first mode write can stay visible in SharedPreferences memory; never adopt it.
    private boolean modeUnconfirmed;
    // SharedPreferences can expose failed commits in memory. Keep the whole
    // confirmed map so a sibling commit cannot persist any part of a failed write.
    private Map<String, String> confirmedAfterFailure;
    // Plan recovery switch saves, by token and owner. Each start and finish
    // advances the revision, so a reader in any engine can prove its choice.
    private final Map<String, String> recoveryPreferenceWrites = new HashMap<>();
    private long recoveryPreferenceRevision;
    // Recovery occurrences Android accepted before their history write failed.
    private final Set<String> unrecordedRecoveries = new HashSet<>();
    // Watch summaries by arrival: the newest reserved and the newest sent.
    private long watchSummaryReserved;
    private long watchSummarySent;
    // In memory only: a new process, or an item an orphaned put overwrote, reasserts its desired summary.
    private long watchSummaryAcknowledged;
    // Watch tickets issued for an accepted load, by order: the load and settings revision the
    // summary was built from, kept until a newer desired item is durably confirmed. A ticket
    // without one, such as a reconstruction or a desired item from before process death, orders
    // by arrival alone; the desired item's durable settings retirement covers process death.
    private final Map<Long, WatchAuthority> watchAuthorities = new HashMap<>();
    private long automaticSamples;
    // Surface publication order. Load ordinals order replacement of the shared
    // accepted snapshot; each surface orders its own publications. Widget, ring
    // and alert-rule saves advance the settings revision, retiring every launcher
    // read tagged before them. Watch input holds unless a save that may change it began.
    private long snapshotLoads;
    private long acceptedSnapshotLoad;
    private long widgetIssued;
    private WidgetTicket widgetPending;
    private WidgetDelivery widgetDelivery;
    private final Map<String, SettingsWrite> surfaceSettingsWrites = new HashMap<>();
    private long surfaceSettingsRevision;
    // The newest settled revision, and the revision at which the last save that may change the
    // watch summary's content began or, its outcome unknown, was detached. Watch input built
    // under a settled revision at or after that floor still holds.
    private long surfaceSettingsSettled;
    private long watchSettingsFloor;

    public ConnectionCacheEngine(Backend backend) { this(backend, System::currentTimeMillis); }
    public ConnectionCacheEngine(Backend backend, LongSupplier clock) { this(backend, new MemoryBackend(), clock, true); }
    public ConnectionCacheEngine(Backend backend, Backend modeBackend, LongSupplier clock, boolean mockAllowed) {
        this.backend = backend; this.modeBackend = modeBackend; this.clock = clock; this.mockAllowed = mockAllowed;
    }

    /** One data-mode authority shared by every engine in this process. */
    private Map<String, String> modeRecord() {
        if (confirmedModeRecord == null) {
            if (modeUnconfirmed) return null;
            Map<String, String> stored = modeBackend.read();
            try {
                UUID.fromString(stored.get("installId"));
                if (!MODES.contains(stored.get("mode")) || Long.parseLong(stored.get("generation")) < 0L) return null;
            } catch (RuntimeException invalid) { return null; }
            confirmedModeRecord = new LinkedHashMap<>(stored);
        }
        // Retire Debug Mock durably before exposing Live. Retain the confirmed
        // source record so a failed commit cannot admit its in-memory candidate.
        if (!mockAllowed && "mock".equals(confirmedModeRecord.get("mode"))
                && !commitModeChange(confirmedModeRecord, "live")) {
            throw new IllegalStateException("Data mode storage failed.");
        }
        return confirmedModeRecord;
    }
    private Long modeGeneration() {
        Map<String, String> record = modeRecord();
        return record == null ? null : Long.parseLong(record.get("generation"));
    }
    private boolean generationCurrent(Long generation) {
        return generation == null || generation.equals(modeGeneration());
    }
    public synchronized Map<String, Object> readMode() {
        Map<String, String> record = modeRecord();
        Map<String, Object> view = new LinkedHashMap<>();
        view.put("initialized", record != null);
        view.put("mockAllowed", mockAllowed);
        view.put("switching", !modeSwitches.isEmpty());
        if (record != null) {
            view.put("installId", record.get("installId"));
            view.put("mode", record.get("mode"));
            view.put("generation", Long.parseLong(record.get("generation")));
        }
        return view;
    }
    /** Writes the first record once; [legacyMock] is honored only where Mock is allowed. */
    public synchronized Map<String, Object> initializeMode(boolean legacyMock) {
        if (modeRecord() == null) {
            Map<String, String> record = new LinkedHashMap<>();
            record.put("installId", unique());
            record.put("mode", legacyMock && mockAllowed ? "mock" : "live");
            record.put("generation", "0");
            if (!commitMode(record)) throw new IllegalStateException("Data mode storage failed.");
        }
        return readMode();
    }
    /** Serializes the secure-storage read as well as the first mode write. */
    public synchronized void beginModeImport(String owner, Consumer<String> ready, Consumer<Exception> failure) {
        modeImports.addLast(new ModeImport(owner, ready, failure));
        advanceModeImport();
    }

    public synchronized void finishModeImport(String owner, String token, Boolean legacyMock) {
        if (activeModeImport == null || !activeModeImport.owner.equals(owner)
                || !activeModeImport.token.equals(token)) {
            throw new IllegalStateException("Data mode import unavailable.");
        }
        try {
            if (legacyMock != null) initializeMode(legacyMock);
        } finally {
            activeModeImport = null;
            advanceModeImport();
        }
    }

    private void advanceModeImport() {
        while (activeModeImport == null && !modeImports.isEmpty()) {
            ModeImport request = modeImports.removeFirst();
            try {
                if (modeRecord() != null) {
                    request.ready.accept(null);
                } else if (!mockAllowed) {
                    initializeMode(false);
                    request.ready.accept(null);
                } else {
                    activeModeImport = request;
                    request.ready.accept(request.token);
                }
            } catch (RuntimeException error) {
                activeModeImport = null;
                request.failure.accept(error);
            }
        }
    }
    private boolean commitMode(Map<String, String> record) {
        boolean committed;
        try { committed = modeBackend.commit(record); } catch (RuntimeException error) { committed = false; }
        if (committed) { confirmedModeRecord = new LinkedHashMap<>(record); modeUnconfirmed = false; }
        else if (confirmedModeRecord == null) modeUnconfirmed = true;
        return committed;
    }
    private boolean commitModeChange(Map<String, String> record, String mode) {
        long generation = Long.parseLong(record.get("generation"));
        if (generation == Long.MAX_VALUE) return false;
        Map<String, String> next = new LinkedHashMap<>(record);
        next.put("mode", mode);
        next.put("generation", Long.toString(generation + 1));
        return commitMode(next);
    }
    /** Captures one operation's mode; admission is closed while a switch drains. */
    public synchronized Map<String, Object> beginOperation() {
        if (modeRecord() == null || !modeSwitches.isEmpty()) throw new IllegalStateException("Data mode unavailable.");
        Map<String, Object> view = readMode();
        view.put("requestId", unique());
        return view;
    }

    public synchronized void beginAfterSwitch(String owner, Consumer<Map<String, Object>> success,
            Consumer<Exception> failure) {
        modeAdmissions.addLast(new ModeAdmission(owner, success, failure));
        admitWaitingOperations();
    }

    private void admitWaitingOperations() {
        while (modeSwitches.isEmpty() && !modeAdmissions.isEmpty()) {
            ModeAdmission request = modeAdmissions.removeFirst();
            try {
                request.success.accept(beginOperation());
            } catch (RuntimeException error) {
                request.failure.accept(error);
            }
        }
    }

    /** v9 has no ownership fields. Only its empty tap in the initial mode may refresh. */
    public synchronized Map<String, Object> captureLegacyWatchRefresh(byte[] payload) {
        if (payload == null || payload.length != 0 || !modeSwitches.isEmpty()) return null;
        Long generation = modeGeneration();
        if (generation == null || generation != 0L) return null;
        return beginOperation();
    }
    /**
     * A v10 tap names its summary's install and generation. Only the current owner may refresh;
     * a tap from a retired generation, a Demo tap after the return to Live included, resends.
     */
    public synchronized Map<String, Object> captureWatchRefresh(String installId, long generation) {
        Map<String, String> record = modeRecord();
        if (record == null || !modeSwitches.isEmpty() || !record.get("installId").equals(installId)
                || generation != Long.parseLong(record.get("generation"))) return null;
        Map<String, Object> operation = beginOperation();
        operation.put("ordered", true);
        return operation;
    }
    public synchronized boolean operationCurrent(long generation) {
        return modeSwitches.isEmpty() && generationCurrent(generation);
    }

    /** Orders a launcher delivery against the durable mode write; a draining switch closes it. */
    public synchronized void deliverWidgetIfModeCurrent(String installId, Long generation, Runnable deliver) {
        Map<String, String> record = modeRecord();
        if (!modeSwitches.isEmpty()) return;
        if (record == null ? installId == null && generation == null
                : record.get("installId").equals(installId) && Long.valueOf(record.get("generation")).equals(generation)) {
            deliver.run();
        }
    }
    /**
     * Delivers views rendered from the publication stored under [sequence] while the mode write is
     * current and [stored] still reads that sequence. A widget's first frame of ticketed rows
     * ([rows] shown in the views and not yet [shown] there) also requires everything they committed
     * under: accepted load, settings revision and selection; otherwise [refused] runs instead. A
     * widget that already shows them keeps redrawing them, as on resize, until replacement rows
     * commit; a frame showing none needs no proof. [renewable] reads the durable flags that the
     * stored rows are a confirmed full publication of the saved settings, which a save clears before
     * writing, and that no newer load was accepted since they committed.
     */
    public synchronized void deliverWidgetIfCurrent(String installId, Long generation, Long sequence, boolean rows,
            Supplier<Long> stored, BooleanSupplier shown, BooleanSupplier renewable, Runnable deliver,
            Runnable refused) {
        deliverWidgetIfModeCurrent(installId, generation, () -> {
            if (!Objects.equals(stored.get(), sequence)) return;
            if (rows && !shown.getAsBoolean() && !widgetDeliveryCurrent(sequence, renewable)) refused.run();
            else deliver.run();
        });
    }
    private boolean widgetDeliveryCurrent(Long sequence, BooleanSupplier renewable) {
        WidgetDelivery delivery = widgetDelivery;
        if (sequence == null) return false;
        if (delivery == null) {
            // A restart lost the authority. Synthetic rows carry no source proof, so their
            // confirmed full publication in this generation, unsuperseded before the restart,
            // renews it until this process accepts a load or begins a save. Live rows wait for
            // the next publication.
            Map<String, String> record = modeRecord();
            return record != null && !"live".equals(record.get("mode")) && acceptedSnapshotLoad == 0
                && surfaceSettingsWrites.isEmpty() && renewable.getAsBoolean();
        }
        if (delivery.sequence != sequence) return false;
        WidgetTicket authority = delivery.authority;
        return authority.load == acceptedSnapshotLoad
            && surfaceCurrent(authority.generation, authority.settingsRevision, authority.selection);
    }
    /** Scoped provider work runs only in the current Live generation. */
    private boolean liveCurrent(Long generation) {
        return generation == null || operationCurrent(generation) && "live".equals(confirmedModeRecord.get("mode"));
    }
    /** A short effect (send initiation, OAuth settlement) that a switch waits for. */
    public synchronized String enterEffect(String owner, long generation) {
        return enterEffect(owner, generation, false);
    }
    /** A [settlement] lease covers a sent OAuth refresh until its rotation is stored. */
    public synchronized String enterEffect(String owner, long generation, boolean settlement) {
        if (!operationCurrent(generation) || modeRecord() == null) return null;
        String lease = unique();
        modeLeases.put(lease, new ModeLease(owner, generation, settlement));
        return lease;
    }
    public synchronized void exitEffect(String owner, String lease, boolean unresolved) {
        ModeLease held = modeLeases.get(lease);
        if (held == null || !held.owner.equals(owner)) return;
        modeLeases.remove(lease);
        if (unresolved) unresolvedModeEffect = true;
        advanceModeSwitch();
    }
    public synchronized void switchMode(String owner, String mode, Consumer<Map<String, Object>> success,
            Consumer<Exception> failure) {
        if (!MODES.contains(mode) || ("mock".equals(mode) && !mockAllowed))
            throw new IllegalArgumentException("Invalid data mode.");
        if (modeRecord() == null) throw new IllegalStateException("Data mode unavailable.");
        modeSwitches.add(new ModeSwitch(owner, mode, success, failure));
        advanceModeSwitch();
    }
    private void advanceModeSwitch() {
        while (!modeSwitches.isEmpty() && modeLeases.isEmpty()
                && leases.values().stream().noneMatch(lease -> lease.scoped)) {
            ModeSwitch request = modeSwitches.removeFirst();
            boolean unresolved = unresolvedModeEffect;
            unresolvedModeEffect = false;
            Map<String, String> record = modeRecord();
            if (!request.mode.equals(record.get("mode")) && !commitModeChange(record, request.mode)) {
                // The old record and generation stay authoritative, and a
                // drained storage failure stays pending for the next switch.
                unresolvedModeEffect |= unresolved;
                request.failure.accept(new ModeWriteFailure(unresolved));
                continue;
            }
            Map<String, Object> view = readMode();
            view.put("unresolved", unresolved);
            request.success.accept(view);
        }
        admitWaitingOperations();
    }

    public static final class ModeWriteFailure extends IllegalStateException {
        public final boolean unresolvedStorageFailure;

        ModeWriteFailure(boolean unresolvedStorageFailure) {
            super("Data mode storage failed.");
            this.unresolvedStorageFailure = unresolvedStorageFailure;
        }
    }

    private Map<String, String> readAll() {
        Map<String, String> all = new LinkedHashMap<>(
            confirmedAfterFailure == null ? backend.read() : confirmedAfterFailure);
        retainConfirmedCredentials(all);
        return all;
    }
    private boolean commit(Map<String, String> values) {
        Map<String, String> prior = readAll();
        boolean committed;
        try { committed = backend.commit(values); } catch (RuntimeException error) { committed = false; }
        confirmedAfterFailure = committed ? null : prior;
        return committed;
    }
    private void persistNotice(String connection, Map<String, String> state) {
        Map<String, String> all = readAll();
        for (String key : NOTICE_KEYS) {
            all.remove(connection + "." + key);
            if (state.containsKey(key)) all.put(connection + "." + key, state.get(key));
        }
        if (!commit(all)) throw new IllegalStateException("Connection notice storage failed.");
    }
    private void retainConfirmedCredentials(Map<String, String> all) {
        // Restore fenced credentials before caller mutations so sibling writes
        // cannot make an uncertain candidate durable.
        failedCommitPriorState.forEach((fencedConnection, prior) -> {
            if (!fenced.contains(fencedConnection)) return;
            String prefix = fencedConnection + ".";
            all.keySet().removeIf(key -> key.startsWith(prefix) && !NOTICE_KEYS.contains(key.substring(prefix.length())));
            prior.forEach((key, value) -> { if (!NOTICE_KEYS.contains(key)) all.put(prefix + key, value); });
        });
    }
    public synchronized Map<String, Object> readNotice(String connection) {
        requireConnection(connection);
        Map<String, String> all = readAll();
        Map<String, Object> notice = new LinkedHashMap<>();
        String event = all.get(connection + ".rejectionEvent");
        if (event != null) {
            UUID.fromString(event);
            String dismissed = all.get(connection + ".rejectionDismissed");
            if (!"true".equals(dismissed) && !"false".equals(dismissed))
                throw new IllegalStateException("Connection notice unavailable.");
            notice.put("eventId", event);
            notice.put("dismissed", "true".equals(dismissed));
        }
        return notice;
    }
    public synchronized boolean dismissNotice(String connection, String event) {
        Map<String, String> state = state(connection);
        if (!event.equals(state.get("rejectionEvent"))) return false;
        if ("true".equals(state.get("rejectionDismissed"))) return true;
        state.put("rejectionDismissed", "true"); persistNotice(connection, state); return true;
    }
    private static void reject(Map<String, String> state) {
        String identity = state.get("committedConnection");
        if (identity == null) { identity = unique(); state.put("committedConnection", identity); }
        if (!identity.equals(state.get("rejectionEvent"))) {
            state.put("rejectionEvent", identity); state.put("rejectionDismissed", "false");
        }
    }

    private static String unique() { return UUID.randomUUID().toString(); }
    private static void requireConnection(String connection) {
        if (!CONNECTIONS.contains(connection)) throw new IllegalArgumentException("Invalid connection.");
    }
    private Map<String, String> state(String connection) {
        requireConnection(connection);
        Map<String, String> all = readAll();
        Map<String, String> state = new LinkedHashMap<>();
        String prefix = connection + ".";
        all.forEach((key, value) -> { if (key.startsWith(prefix)) state.put(key.substring(prefix.length()), value); });
        if (state.isEmpty()) { state.put("mode", "legacy"); return state; }
        if (!"1".equals(state.get("lifecycleVersion")) || !state.containsKey("generation")
                || !state.containsKey("revision") || !state.containsKey("epoch")
                || !Arrays.asList("active", "pending", "migration", "deleted", "legacy").contains(state.get("mode"))) {
            throw new IllegalStateException("Credential lifecycle unavailable.");
        }
        if ("active".equals(state.get("mode")) && (!state.containsKey("slot") || !state.containsKey("identity"))) {
            throw new IllegalStateException("Credential lifecycle unavailable.");
        }
        return state;
    }
    private void persist(String connection, Map<String, String> state) {
        Map<String, String> prior = readAll();
        Map<String, String> all = new LinkedHashMap<>(prior);
        String prefix = connection + ".";
        all.keySet().removeIf(key -> key.startsWith(prefix));
        state.forEach((key, value) -> all.put(prefix + key, value));
        if (!commit(all)) {
            fenceCredential(connection, prior);
            throw new IllegalStateException("Credential lifecycle storage failed.");
        }
        ClockOrder order = clockOrders.get(connection);
        if (order != null && !same(state, order.version, false)) clockOrders.remove(connection);
        if (selectionReadExclusion(connection, state) == null)
            selectionReadExclusions.remove(connection);
    }
    private void fenceCredential(String connection, Map<String, String> prior) {
        fenced.add(connection);
        failedCommitPriorState.computeIfAbsent(connection, ignored -> {
            // Preserve emptiness; only state() supplies the legacy default.
            String prefix = connection + ".";
            Map<String, String> safe = new LinkedHashMap<>();
            prior.forEach((key, value) -> { if (key.startsWith(prefix)) safe.put(key.substring(prefix.length()), value); });
            return safe;
        });
    }
    private void persistPairedSelection(String connection, Map<String, String> state) {
        try {
            persist(connection, state);
        } catch (IllegalStateException failure) {
            pairedSelectionFailures.computeIfAbsent(connection, ignored -> unique());
            throw failure;
        }
    }

    public synchronized boolean isPairedSelectionFenced(String connection) {
        requireConnection(connection);
        return pairedSelectionFailures.containsKey(connection);
    }

    /** Proves report exclusion while this exact paired-save fence is still in force. */
    public synchronized Map<String, String> pairedSelectionExclusion(String connection, Long generation) {
        requireConnection(connection);
        String fence = pairedSelectionFailures.get(connection);
        if (fence == null || !liveCurrent(generation)) return null;
        return exclusionProof(state(connection), fence);
    }

    private static Map<String, String> exclusionProof(Map<String, String> state, String token) {
        Map<String, String> proof = new LinkedHashMap<>();
        for (String key : Arrays.asList("generation", "revision", "epoch")) proof.put(key, state.get(key));
        if (proof.containsValue(null)) return null;
        proof.put("absentRead", token);
        return Collections.unmodifiableMap(proof);
    }

    private Map<String, String> selectionReadExclusion(String connection, Map<String, String> state) {
        Map<String, String> proof = selectionReadExclusions.get(connection);
        return proof != null && "active".equals(state.get("mode"))
                && proof.equals(exclusionProof(state, proof.get("absentRead"))) ? proof : null;
    }
    private static String legacyKey(String connection) {
        if ("openai.plan".equals(connection)) return "wardpulse.codex.account-session";
        if ("anthropic.plan".equals(connection)) return "wardpulse.claude.account-session";
        if ("openai.platform".equals(connection)) return "wardpulse.openai.admin-api-key";
        return "wardpulse." + connection + ".secret";
    }
    private static boolean validBackup(Map<String, String> state, String connection) {
        return "active".equals(state.get("mode")) && legacyKey(connection).equals(state.get("backupKey"))
            && state.get("slot").equals(state.get("backupSlot"))
            && state.get("generation").equals(state.get("backupGeneration"))
            && state.get("revision").equals(state.get("backupRevision"));
    }
    private static void removeBackup(Map<String, String> state) {
        state.remove("backupKey"); state.remove("backupSlot"); state.remove("backupGeneration"); state.remove("backupRevision");
    }
    private static void bindBackup(Map<String, String> state) {
        if (!state.containsKey("backupKey")) return;
        state.put("backupSlot", state.get("slot")); state.put("backupGeneration", state.get("generation"));
        state.put("backupRevision", state.get("revision"));
    }
    private static void barrier(Map<String, String> state, String mode) {
        state.put("lifecycleVersion", "1");
        state.put("generation", unique());
        state.put("revision", unique());
        state.put("epoch", unique());
        state.put("mode", mode);
        state.remove("claudePlanRetired");
        if ("deleted".equals(mode)) state.remove("pairedSelection");
        SNAPSHOT_KEYS.forEach(state::remove);
    }
    private static void retire(Map<String, String> state, String slot) {
        if (slot == null || slot.isEmpty()) return;
        List<String> slots = retired(state);
        if (!slots.contains(slot)) slots.add(slot);
        state.put("retired", joinSlots(slots));
    }
    private static String joinSlots(List<String> slots) {
        StringBuilder result = new StringBuilder();
        for (String slot : slots) { if (result.length() > 0) result.append("\n"); result.append(slot); }
        return result.toString();
    }
    private static List<String> retired(Map<String, String> state) {
        String slots = state.get("retired");
        return slots == null || slots.isEmpty() ? new ArrayList<>() : new ArrayList<>(Arrays.asList(slots.split("\n")));
    }
    private static void retireLegacyKeys(String connection, Map<String, String> state) {
        retire(state, legacyKey(connection));
        if ("openai.plan".equals(connection)) retire(state, "wardpulse.codex-companion.config");
        if ("anthropic.plan".equals(connection)) retire(state, "wardpulse.anthropic.plan.secret");
    }
    private static void deleteCredential(String connection, Map<String, String> state) {
        for (String key : Arrays.asList("slot", "previousSlot", "pendingSlot", "backupKey", "previousBackupKey"))
            retire(state, state.get(key));
        retireLegacyKeys(connection, state);
        barrier(state, "deleted");
        Arrays.asList("slot", "identity", "previousSlot", "previousIdentity", "previousMode",
                "pendingSlot", "previousBackupKey").forEach(state::remove);
        removeBackup(state);
    }
    private static boolean same(Map<String, String> state, Map<String, String> expected, boolean credentialRevision) {
        return "active".equals(state.get("mode")) && expected != null
            && !expected.containsKey("absentRead") && !expected.containsKey("conflict")
            && state.get("generation").equals(expected.get("generation"))
            && state.get("identity").equals(expected.get("identity"))
            && (credentialRevision ? state.get("revision").equals(expected.get("revision"))
                : state.get("epoch").equals(expected.get("epoch")));
    }
    private static boolean reconnectSelection(Map<String, String> state, Map<String, String> expected) {
        String mode = state.get("mode");
        return mode.equals(expected.get("reconnectMode"))
            && Objects.equals(state.get("epoch"), expected.get("epoch"))
            && (same(state, expected, true) || (("deleted".equals(mode) || "pending".equals(mode))
                && !expected.containsKey("absentRead") && !expected.containsKey("conflict")
                && state.get("generation").equals(expected.get("generation"))
                && state.get("revision").equals(expected.get("revision"))
                && expected.get("identity") == null));
    }

    /** Orders foreground SDK initiation against Live and credential retirement. */
    public synchronized boolean admitForegroundSelection(String connection, long generation,
            Map<String, String> expected, BooleanSupplier current, Runnable initiate) {
        if (!liveCurrent(generation) || fenced.contains(connection)
                || !reconnectSelection(state(connection), expected) || !current.getAsBoolean()) return false;
        initiate.run();
        return true;
    }

    private static Map<String, Object> view(Map<String, String> state) { return new LinkedHashMap<>(state); }

    /** Network exclusion is separate: user credential barriers never wait for it. */
    public synchronized void acquireFetch(String owner, String connection, Consumer<Map<String, Object>> success) {
        // Unscoped requests never retire, so they never fail when granted.
        acquireFetch(owner, connection, null, success, ignored -> {});
    }
    /**
     * A non-null [generation] binds the fetch to one Live data-mode operation.
     * A queued request whose generation retires is failed instead of granted.
     */
    public synchronized void acquireFetch(String owner, String connection, Long generation,
            Consumer<Map<String, Object>> success, Consumer<Exception> failure) {
        requireConnection(connection);
        if (!liveCurrent(generation)) throw new IllegalStateException("Data mode retired.");
        FetchPending pending = new FetchPending(owner, connection, generation, success, failure);
        if (fetches.containsKey(connection)) fetchQueues.computeIfAbsent(connection, ignored -> new ArrayDeque<>()).add(pending);
        else startFetch(pending);
    }
    private void startFetch(FetchPending pending) {
        FetchLease lease = new FetchLease(pending.owner, unique(), pending.generation); fetches.put(pending.connection, lease);
        pending.success.accept(Collections.singletonMap("fetchTicket", lease.ticket));
    }
    public synchronized boolean validFetch(String owner, String connection, String ticket) {
        return validFetch(owner, connection, ticket, false);
    }
    public synchronized boolean validFetch(String owner, String connection, String ticket, boolean forAdmission) {
        if (!ownsFetch(owner, connection, ticket)) return false;
        Long generation = fetches.get(connection).generation;
        return forAdmission ? liveCurrent(generation) : generationCurrent(generation);
    }
    private boolean ownsFetch(String owner, String connection, String ticket) {
        FetchLease lease = fetches.get(connection);
        return lease != null && lease.owner.equals(owner) && lease.ticket.equals(ticket);
    }
    /** Persist automatic polling cadence independently of credential/cache transactions. */
    public synchronized Map<String, Object> claimAutomatic(String owner, String connection, String ticket,
            Map<String, String> expected, long intervalMillis) {
        return claimAutomatic(owner, connection, ticket, expected, intervalMillis, false);
    }
    /** [cacheOnly] reports cadence without admitting, so the caller never opens a transport. */
    public synchronized Map<String, Object> claimAutomatic(String owner, String connection, String ticket,
            Map<String, String> expected, long intervalMillis, boolean cacheOnly) {
        requireConnection(connection);
        Map<String, String> state = state(connection);
        if (!ownsFetch(owner, connection, ticket) || !liveCurrent(fetches.get(connection).generation) || fenced.contains(connection)
                || !same(state, expected, true) || !same(state, expected, false))
            throw new IllegalStateException("Automatic fetch superseded.");
        if (intervalMillis < 300000L || intervalMillis > 3600000L)
            throw new IllegalArgumentException("Invalid automatic interval.");
        long now = clock.getAsLong();
        Map<String, Object> result = new LinkedHashMap<>();
        // Orders competing loads' cadence observations by when this engine made them.
        result.put("sample", ++automaticSamples);
        // Both decisions report the confirmed anchor that reset wakes count from.
        boolean anchored = state.get("generation").equals(state.get("automaticGeneration"))
                && state.get("identity").equals(state.get("automaticIdentity"));
        if (cacheOnly) {
            long anchor = anchored ? Long.parseLong(state.get("automaticAt")) : now;
            result.put("admitted", false);
            result.put("nextEligible", Math.max(now, Math.addExact(Math.min(anchor, now), intervalMillis)));
            if (anchored) result.put("automaticAt", Math.min(anchor, now));
            result.put("order", cacheOrder(connection, state, minimumEra(connection, state, confirmedEra(state))));
            return result;
        }
        if (anchored) {
            long previousAnchor = Long.parseLong(state.get("automaticAt"));
            long anchor = Math.min(previousAnchor, now);
            long due = Math.addExact(anchor, intervalMillis);
            if (now < due) {
                // Persist the first corrected sample so later calls keep the same anchor.
                if (anchor != previousAnchor) persistAutomaticAnchor(connection, state, anchor);
                result.put("admitted", false); result.put("nextEligible", due); result.put("automaticAt", anchor);
                Long confirmed = confirmedEra(state);
                result.put("order", cacheOrder(connection, state, minimumEra(connection, state, confirmed)));
                return result;
            }
        }
        persistAutomaticAnchor(connection, state, now);
        result.put("admitted", true); result.put("automaticAt", now); return result;
    }
    /**
     * Whether cadence claimed under [expected] still belongs to the confirmed credential.
     * Like the claim's own anchor, it follows generation and identity, so a snapshot epoch
     * change keeps it. Unreadable or fenced state throws instead of proving retirement.
     */
    public synchronized boolean ownsAutomatic(String connection, Map<String, String> expected) {
        if (fenced.contains(connection)) throw new IllegalStateException("Credential lifecycle unavailable.");
        Map<String, String> state = state(connection);
        return state.get("identity") != null && state.get("generation").equals(expected.get("generation"))
            && state.get("identity").equals(expected.get("identity"));
    }
    /** Orders watch summaries by arrival across engines in this process. */
    public synchronized long reserveWatchSummary() {
        return ++watchSummaryReserved;
    }
    /** Allocates above [floor], the newest order this install published before process death. */
    public synchronized long reserveWatchSummary(long floor) {
        watchSummaryReserved = Math.max(watchSummaryReserved, floor);
        return reserveWatchSummary();
    }
    /**
     * A watch ticket above [floor] for a summary built from the accepted [load] under the settled
     * [settingsRevision], or null when a newer load was accepted, a save that may change the
     * summary's content began after the revision or the mode generation changed. Launcher-only
     * saves, in flight or settled, keep the revision's authority. The accepted load takes fresh
     * tickets for the same snapshot without loading again. A null [load] carries no surface
     * authority.
     */
    public synchronized Long issueWatchSummary(long floor, Long load, Long generation, Long settingsRevision) {
        if (load == null) return reserveWatchSummary(floor);
        if (settingsRevision == null || load != acceptedSnapshotLoad
                || !surfaceCurrent(generation, null, null) || !watchSettingsCurrent(settingsRevision)) {
            return null;
        }
        long ticket = reserveWatchSummary(floor);
        watchAuthorities.put(ticket, new WatchAuthority(load, settingsRevision));
        return ticket;
    }
    /** Whether the accepted load and settings revision [sequence] was issued against still hold. */
    public synchronized boolean watchSummaryCurrent(long sequence) {
        WatchAuthority authority = watchAuthorities.get(sequence);
        return authority == null || authority.load == acceptedSnapshotLoad
            && watchSettingsCurrent(authority.settingsRevision);
    }
    /** Whether [ticket] may still be sent; a later arrival that was already sent supersedes it. */
    public synchronized boolean claimWatchSummary(long ticket) {
        if (ticket <= watchSummarySent) return false;
        watchSummarySent = ticket;
        return true;
    }
    /**
     * Runs [commit], the durable write of desired publication [sequence], only while the load
     * and settings it was issued against still hold, so a settings save orders before the write
     * (which it then refuses) or after it (when its durable retirement marks the written item).
     * Null when superseded. A confirmed write releases older authorities; a failed one keeps the
     * still-desired item's.
     */
    public synchronized Boolean commitWatchSummary(long sequence, BooleanSupplier commit) {
        if (!watchSummaryCurrent(sequence)) return null;
        boolean committed = commit.getAsBoolean();
        if (committed) watchAuthorities.keySet().removeIf(ticket -> ticket < sequence);
        return committed;
    }
    /**
     * Whether desired publication [sequence], already built, is still valid input for a newer
     * accepted load that does not publish: its settings revision still holds. The accepted load
     * then adopts it, so its outstanding or reasserted put is not retired as an older load's.
     * Only the authority to start a put follows the load ({@link #watchSummaryCurrent}).
     */
    public synchronized boolean watchSummaryEstablished(long sequence) {
        WatchAuthority authority = watchAuthorities.get(sequence);
        if (authority == null) return true;
        if (!watchSettingsCurrent(authority.settingsRevision)) return false;
        authority.load = acceptedSnapshotLoad;
        return true;
    }
    public synchronized Boolean admitWatchSummary(long ticket, Map<String, Map<String, String>> versions) {
        return admitWatchSummary(ticket, versions, Collections.emptyMap(), Collections.emptyMap(), Collections.emptyMap());
    }
    /**
     * Admits the send of [ticket] in the same step that proves its report or failure selection,
     * as {@link #validAll} would, so a credential retirement or cache write in this mode
     * generation orders before or after the send. Null [versions] carry no selection proof,
     * leaving arrival order alone; null means the proof, or the load and settings [ticket] was
     * issued against ({@link #watchSummaryCurrent}), is stale, and consumes no ticket.
     */
    public synchronized Boolean admitWatchSummary(long ticket, Map<String, Map<String, String>> versions,
            Map<String, Long> attemptClockEras, Map<String, ? extends Map<String, ?>> payloadOrders,
            Map<String, String> emptyCacheOrders) {
        if (!watchSummaryCurrent(ticket)) return null;
        if (versions != null && !validAll(versions, attemptClockEras, payloadOrders, emptyCacheOrders)) return null;
        return claimWatchSummary(ticket);
    }
    /**
     * Whether the durable mode record owes Wear an empty current-generation summary in place of
     * the desired publication [installId, generation]; null fields mean none or a v9-only one.
     * Without a v10 publication, generation 0 is an initial Live upgrade, which Dart seeds from
     * retained input; any later generation followed a committed transition.
     */
    public synchronized boolean watchPublicationOwed(String installId, Long generation) {
        Map<String, String> record = modeRecord();
        if (record == null || !modeSwitches.isEmpty()) return false;
        long current = Long.parseLong(record.get("generation"));
        if (installId == null) return current > 0L;
        return !installId.equals(record.get("installId")) || generation == null || generation != current;
    }
    /**
     * Leases the actual put of desired publication [sequence], ordered against mode commits as
     * any send effect is, after proving its install, generation, selection, accepted load and
     * settings revision again. Null while a switch drains, or when a commit, a newer accepted
     * load or a settings save retired it or its selection proof expired. A v9-only publication
     * predates the record and stays current until the first transition; with no record there is
     * nothing to order against, so its lease is empty.
     */
    public synchronized String enterWatchSend(String owner, long sequence, String installId, Long generation,
            Map<String, Map<String, String>> versions, Map<String, Long> attemptClockEras,
            Map<String, ? extends Map<String, ?>> payloadOrders, Map<String, String> emptyCacheOrders) {
        if (!watchSummaryCurrent(sequence)) return null;
        if (versions != null && !validAll(versions, attemptClockEras, payloadOrders, emptyCacheOrders)) return null;
        Map<String, String> record = modeRecord();
        if (installId == null) {
            if (record == null) return "";
            return "0".equals(record.get("generation")) ? enterEffect(owner, 0L) : null;
        }
        if (record == null || generation == null || !installId.equals(record.get("installId"))) return null;
        return enterEffect(owner, generation);
    }
    public synchronized boolean watchSummaryAcknowledged(long sequence) {
        return sequence == watchSummaryAcknowledged;
    }
    public synchronized void acknowledgeWatchSummary(long sequence) {
        watchSummaryAcknowledged = sequence;
    }
    /** Forgets the acknowledgement of [sequence] once its item was found overwritten. */
    public synchronized void reassertWatchSummary(long sequence) {
        if (watchSummaryAcknowledged == sequence) watchSummaryAcknowledged = 0L;
    }
    private void persistAutomaticAnchor(String connection, Map<String, String> state, long anchor) {
        Map<String, String> all = readAll();
        all.put(connection + ".automaticGeneration", state.get("generation"));
        all.put(connection + ".automaticIdentity", state.get("identity"));
        all.put(connection + ".automaticAt", Long.toString(anchor));
        // A failed metadata write denies network work but never fences credentials.
        if (!commit(all)) throw new IllegalStateException("Automatic polling storage failed.");
    }
    public synchronized void releaseFetch(String owner, String connection, String ticket) {
        releaseFetch(owner, connection, ticket, null);
    }
    /** Returns whether the reservation was still current when released. */
    public synchronized boolean releaseFetch(String owner, String connection, String ticket, Long generatedAtMillis) {
        if (!ownsFetch(owner, connection, ticket)) return false;
        FetchLease lease = fetches.remove(connection);
        try {
            boolean current = generationCurrent(lease.generation);
            // A retired operation releases its reservation without observing its report.
            if (current && generatedAtMillis != null && lease.order != null && valid(connection, lease.order.version))
                lease.order.observe(lease.era, generatedAtMillis);
            return current;
        } finally {
            grantNextFetch(connection);
        }
    }
    private void grantNextFetch(String connection) {
        ArrayDeque<FetchPending> queue = fetchQueues.get(connection);
        while (queue != null && !queue.isEmpty()) {
            FetchPending next = queue.removeFirst();
            if (liveCurrent(next.generation)) { startFetch(next); return; }
            // Requested before a mode switch: retire it so current work goes first.
            next.failure.accept(new IllegalStateException("Data mode retired."));
        }
        fetchQueues.remove(connection);
    }

    /** Admit a foreground send while mode, fetch, credential and Activity still belong to it. */
    public synchronized boolean admitForegroundDispatch(String owner, String connection, String ticket,
            Map<String, String> expected, BooleanSupplier activityCurrent) {
        return validFetch(owner, connection, ticket, true) && valid(connection, expected)
            && activityCurrent.getAsBoolean();
    }

    /** Capture the wall clock while this credential still owns the fetch. */
    public synchronized Map<String, Object> stampFetch(String owner, String connection, String ticket,
            Map<String, String> expected) {
        if (!validFetch(owner, connection, ticket) || !valid(connection, expected))
            throw new IllegalStateException("Account fetch superseded.");
        ClockOrder order = clockOrder(connection, state(connection));
        FetchLease lease = fetches.get(connection);
        if (lease.order == null) {
            lease.era = order.admit(clock.getAsLong());
            lease.order = order;
        } else if (lease.order != order) {
            throw new IllegalStateException("Account fetch superseded.");
        }
        Map<String, Object> stamp = new LinkedHashMap<>();
        stamp.put("era", lease.era);
        stamp.put("stamp", fetchStamp(owner, connection, ticket, order.version, lease.era, lease.generation));
        return stamp;
    }

    // A released fetch can still write. Authenticate its stamp without keeping
    // a ticket for every completed request or accepting stamps after recreation.
    private static Mac newStampMac() {
        try {
            Mac mac = Mac.getInstance("HmacSHA256");
            mac.init(new SecretKeySpec(unique().getBytes(StandardCharsets.UTF_8), "HmacSHA256"));
            return mac;
        } catch (GeneralSecurityException error) {
            throw new IllegalStateException("Snapshot ordering unavailable.", error);
        }
    }
    /** A scoped stamp also carries its data-mode generation; unscoped stamps keep three fields. */
    private String fetchStamp(String owner, String connection, String ticket, Map<String, String> version, long era,
            Long generation) {
        String body = era + ":" + ticket + (generation == null ? "" : ":" + generation);
        String binding = connection + "\n" + owner + "\n" + version.get("generation")
            + "\n" + version.get("epoch") + "\n" + version.get("identity") + "\n" + body;
        ByteBuffer digest = ByteBuffer.wrap(stampMac.doFinal(binding.getBytes(StandardCharsets.UTF_8)));
        return body + ":" + new UUID(digest.getLong(), digest.getLong());
    }
    private Long stampedEra(String owner, String connection, Map<String, String> version, String stamp,
            Long requiredGeneration) {
        String[] fields = stamp.split(":", -1);
        if (fields.length != 3 && fields.length != 4) return null;
        try {
            long era = Long.parseLong(fields[0]);
            Long generation = fields.length == 4 ? Long.valueOf(fields[2]) : null;
            if (requiredGeneration != null && !requiredGeneration.equals(generation)) return null;
            if (!stamp.equals(fetchStamp(owner, connection, fields[1], version, era, generation))) return null;
            // Only the current data mode's stamps publish; unscoped ones never read the mode record.
            return generation == null || generation.equals(modeGeneration()) ? era : null;
        } catch (NumberFormatException invalid) { return null; }
    }

    /** Serialize storage and rejection commits; never hold a storage lease during network work. */
    public synchronized void acquire(String owner, String connection, String action,
            Map<String, String> expected, Consumer<Map<String, Object>> success, Consumer<Exception> failure) {
        acquire(owner, connection, action, expected, null, success, failure);
    }
    public synchronized void acquire(String owner, String connection, String action,
            Map<String, String> expected, String fetchTicket, Consumer<Map<String, Object>> success, Consumer<Exception> failure) {
        acquire(owner, connection, action, expected, fetchTicket, null, null, success, failure);
    }
    public synchronized void acquire(String owner, String connection, String action,
            Map<String, String> expected, String fetchTicket, Long readGeneration, String settlementLease,
            Consumer<Map<String, Object>> success, Consumer<Exception> failure) {
        acquire(owner, connection, action, expected, fetchTicket, readGeneration, settlementLease, null, success, failure);
    }
    public synchronized void acquire(String owner, String connection, String action,
            Map<String, String> expected, String fetchTicket, Long readGeneration, String settlementLease,
            BooleanSupplier activityCurrent, Consumer<Map<String, Object>> success, Consumer<Exception> failure) {
        requireConnection(connection);
        if (readGeneration != null && !Arrays.asList("read", "replaceSelection",
                "retryPairedSelection", "retirePairedSelection").contains(action))
            throw new IllegalArgumentException("Invalid scoped credential operation.");
        Pending pending = new Pending(owner, connection, action, expected, fetchTicket, readGeneration, settlementLease, activityCurrent,
            success, failure);
        if (leases.containsKey(connection)) queues.computeIfAbsent(connection, ignored -> new ArrayDeque<>()).add(pending);
        else start(pending);
    }
    private void start(Pending pending) {
        String connection = pending.connection;
        try {
            boolean rejection = "reject".equals(pending.action) || "rejectDelete".equals(pending.action);
            if (rejection && (pending.expected == null || pending.fetchTicket == null))
                throw new IllegalArgumentException("Rejection ownership required.");
            // Cache capture can read a credential before the provider acquires a fetch ticket.
            Long generation = pending.readGeneration;
            if (pending.fetchTicket != null) {
                if (!validFetch(pending.owner, connection, pending.fetchTicket))
                    throw new IllegalStateException("Account fetch superseded.");
                Long fetchGeneration = fetches.get(connection).generation;
                if (generation != null && !generation.equals(fetchGeneration))
                    throw new IllegalStateException("Account fetch superseded.");
                generation = fetchGeneration;
            }
            if (generation != null && !liveCurrent(generation)) {
                // Only the owner of an already-sent rotation may start storage while draining.
                ModeLease settlement = modeLeases.get(pending.settlementLease);
                if (!"refresh".equals(pending.action) || settlement == null || !settlement.settlement
                        || settlement.generation != generation || !settlement.owner.equals(pending.owner))
                    throw new IllegalStateException("Account fetch superseded.");
            }
            boolean retireClaudePlan = "retireClaudePlan".equals(pending.action);
            if (retireClaudePlan && !"anthropic.plan".equals(connection))
                throw new IllegalArgumentException("Invalid retirement.");
            boolean storageFenced = fenced.contains(connection);
            boolean replacement = "replaceSelection".equals(pending.action);
            boolean paired = replacement && pending.readGeneration != null;
            boolean retryPair = "retryPairedSelection".equals(pending.action);
            boolean retirePair = "retirePairedSelection".equals(pending.action);
            boolean pairedFailure = pairedSelectionFailures.containsKey(connection);
            if (storageFenced && !(pairedFailure ? retryPair || retirePair
                    : "reconnect".equals(pending.action) || retireClaudePlan || retirePair))
                throw new IllegalStateException("Credential lifecycle unavailable.");
            if (retryPair || retirePair) {
                if (generation == null || pending.activityCurrent == null)
                    throw new IllegalArgumentException("Foreground recovery ownership required.");
                if (retryPair && !pairedFailure) {
                    pending.success.accept(Collections.singletonMap("accepted", false)); next(connection); return;
                }
            }
            Map<String, String> state = state(connection);
            boolean pendingAction = "complete".equals(pending.action) || "cancel".equals(pending.action);
            boolean matches = pendingAction
                ? "pending".equals(state.get("mode")) && pending.expected != null
                    && state.get("generation").equals(pending.expected.get("generation"))
                    && state.get("revision").equals(pending.expected.get("revision"))
                : same(state, pending.expected, true);
            if (replacement && (pending.expected == null || pending.activityCurrent == null))
                throw new IllegalArgumentException("Replacement ownership required.");
            if ((replacement || "reconnect".equals(pending.action)) && pending.expected != null) {
                matches = reconnectSelection(state, pending.expected);
            }
            if (pending.expected != null && !matches) {
                pending.success.accept(Collections.singletonMap("accepted", false)); next(connection); return;
            }
            if (rejection) {
                if (pending.activityCurrent != null && !pending.activityCurrent.getAsBoolean()) {
                    pending.success.accept(Collections.singletonMap("activityRetired", true)); next(connection); return;
                }
                reject(state);
            }
            if ("reject".equals(pending.action)) {
                persistNotice(connection, state);
                pending.success.accept(Collections.singletonMap("accepted", true)); next(connection); return;
            }
            Lease lease = new Lease(pending.owner, connection, unique(), pending.action, pending.fetchTicket,
                generation != null);
            if ((replacement || retryPair || retirePair || "reconnect".equals(pending.action))
                    && pending.activityCurrent != null && !pending.activityCurrent.getAsBoolean()) {
                pending.success.accept(Collections.singletonMap("activityRetired", true)); next(connection); return;
            }
            if ("reconnect".equals(pending.action)) {
                if ("active".equals(state.get("mode"))) {
                    state.put("previousSlot", state.get("slot"));
                    state.put("previousIdentity", state.get("identity")); state.put("previousMode", "active");
                    if (validBackup(state, connection)) state.put("previousBackupKey", state.get("backupKey"));
                    else state.remove("previousBackupKey");
                } else if ("legacy".equals(state.get("mode")) || "migration".equals(state.get("mode"))) {
                    state.remove("previousSlot"); state.remove("previousIdentity"); state.put("previousMode", "legacy");
                } else if (!"pending".equals(state.get("mode"))) {
                    state.remove("previousSlot"); state.remove("previousIdentity"); state.remove("previousMode");
                }
                retire(state, state.get("slot")); retire(state, legacyKey(connection));
                barrier(state, "pending"); state.remove("slot"); state.remove("identity"); removeBackup(state);
                lease.slot = "wardpulse.connection." + connection + "." + unique();
                retire(state, lease.slot); state.put("pendingSlot", lease.slot); persist(connection, state); fenced.remove(connection); failedCommitPriorState.remove(connection);
            } else if (pendingAction) {
                if (!matches) throw new IllegalStateException("Reconnect superseded.");
                if ("cancel".equals(pending.action)) {
                    // Commit without a lease so a detached owner cannot strand the prior reference.
                    restoreCancelled(state); persist(connection, state);
                    Map<String, Object> answer = view(state); answer.put("accepted", true);
                    pending.success.accept(answer); next(connection); return;
                }
                lease.slot = state.get("pendingSlot");
            } else if (retireClaudePlan) {
                boolean alreadyRetired = "true".equals(state.get("claudePlanRetired"));
                if (!alreadyRetired) {
                    if ("deleted".equals(state.get("mode"))) {
                        // Older deletions may have left the fixed keys unqueued.
                        retireLegacyKeys(connection, state);
                    } else {
                        deleteCredential(connection, state);
                    }
                    state.put("claudePlanRetired", "true");
                }
                if (storageFenced || !alreadyRetired) {
                    // state() supplies the last confirmed data while fenced. Commit before
                    // clearing the fence or granting the secure-storage cleanup lease.
                    persist(connection, state);
                    fenced.remove(connection);
                    failedCommitPriorState.remove(connection);
                }
            } else if (retryPair || retirePair) {
                if (retirePair) deleteCredential(connection, state);
                persistPairedSelection(connection, state);
                fenced.remove(connection);
                failedCommitPriorState.remove(connection);
                pairedSelectionFailures.remove(connection);
                // Repair allows strict reads again. A failed secure read may still omit
                // this exact selection until its credential is read successfully.
                if (retryPair && "active".equals(state.get("mode"))) {
                    selectionReadExclusions.put(connection, exclusionProof(state, unique()));
                } else {
                    selectionReadExclusions.remove(connection);
                }
            } else if ("delete".equals(pending.action) || "rejectDelete".equals(pending.action)) {
                deleteCredential(connection, state);
                persist(connection, state);
            } else if (replacement || "refresh".equals(pending.action)) {
                // A verified replacement reserves an encrypted slot without retiring the
                // current selection or its report until the activation commit.
                if (!replacement && !"active".equals(state.get("mode")))
                    throw new IllegalStateException("Credential changed.");
                lease.slot = "wardpulse.connection." + connection + "." + unique();
                retire(state, lease.slot);
                if (paired) {
                    lease.pairedGeneration = generation;
                    lease.pairedActivity = pending.activityCurrent;
                    lease.pairedExpected = new HashMap<>(pending.expected);
                    persistPairedSelection(connection, state);
                } else {
                    persist(connection, state);
                }
            } else if (!"read".equals(pending.action)) throw new IllegalArgumentException("Invalid credential operation.");
            Map<String, Object> answer = view(state);
            if ("read".equals(pending.action)) {
                Map<String, String> exclusion = selectionReadExclusion(connection, state);
                if (exclusion == null && "active".equals(state.get("mode"))
                        && "true".equals(state.get("pairedSelection"))) {
                    // A cache reader may carry this only if secure storage throws.
                    // A successful confirmation retires it, as does a binding change.
                    exclusion = exclusionProof(state, unique());
                    selectionReadExclusions.put(connection, exclusion);
                }
                if (exclusion != null) answer.put("pairedSelectionExclusion", exclusion);
            }
            if (!validBackup(state, connection)) answer.remove("backupKey");
            answer.put("accepted", true); answer.put("lease", lease.ticket);
            List<String> cleanup = retired(state);
            cleanup.removeIf(slot -> !canCleanSlot(connection, state, lease, slot)
                || recoveryCleanups.values().stream().anyMatch(held -> held.cleanupSlots.contains(slot)));
            boolean recovery = retryPair || retirePair;
            if (recovery) {
                // Recovery has committed. Reserve only the retired keys while secure
                // cleanup runs so reconciliation can read the durable selection.
                lease.cleanupSlots = new ArrayList<>(cleanup);
                recoveryCleanups.put(lease.ticket, lease);
            } else {
                leases.put(connection, lease);
            }
            answer.put("cleanupSlots", cleanup);
            if (lease.slot != null) answer.put("writeSlot", lease.slot);
            pending.success.accept(answer);
            if (recovery && !leases.containsKey(connection)) next(connection);
        } catch (Exception error) { pending.failure.accept(error); next(connection); }
    }
    /** Restore the confirmed prior connection under the reconnect generation. */
    private static void restoreCancelled(Map<String, String> state) {
        String previous = state.remove("previousSlot"); String previousIdentity = state.remove("previousIdentity");
        String previousMode = state.remove("previousMode"); String backup = state.remove("previousBackupKey");
        if (backup != null) state.put("backupKey", backup);
        state.remove("pendingSlot"); state.put("mode", previous != null ? "active" : "legacy".equals(previousMode) ? "legacy" : "deleted");
        if (previous != null) { state.put("slot", previous); state.put("identity", previousIdentity); bindBackup(state); }
    }
    private void next(String connection) {
        ArrayDeque<Pending> queue = queues.get(connection);
        if (queue != null && !queue.isEmpty()) start(queue.removeFirst());
        else queues.remove(connection);
    }
    private Lease lease(String owner, String connection, String ticket) {
        Lease lease = leases.get(connection);
        if (lease == null || !lease.owner.equals(owner) || !lease.ticket.equals(ticket))
            throw new IllegalStateException("Credential operation superseded.");
        return lease;
    }
    private Lease recoveryCleanup(String owner, String connection, String ticket) {
        Lease cleanup = recoveryCleanups.get(ticket);
        if (cleanup != null && (!cleanup.owner.equals(owner) || !cleanup.connection.equals(connection)))
            throw new IllegalStateException("Credential operation superseded.");
        return cleanup;
    }
    public synchronized Map<String, Object> prepareMigration(String owner, String connection, String ticket) {
        Lease lease = lease(owner, connection, ticket);
        Map<String, String> state = state(connection);
        if (!"read".equals(lease.action) || (!Arrays.asList("legacy", "migration").contains(state.get("mode"))
                && !validBackup(state, connection)))
            throw new IllegalStateException("Credential changed.");
        if (!"active".equals(state.get("mode"))) barrier(state, "migration");
        lease.slot = "wardpulse.connection." + connection + "." + unique();
        retire(state, lease.slot); persist(connection, state);
        Map<String, Object> result = view(state); result.put("writeSlot", lease.slot); return result;
    }
    public synchronized Map<String, Object> finish(String owner, String connection, String ticket, String operation, String identity) {
        return finish(owner, connection, ticket, operation, identity, null, null);
    }
    public synchronized Map<String, Object> finish(String owner, String connection, String ticket, String operation,
            String identity, String snapshot, Long generatedAt) {
        Lease cleanup = recoveryCleanup(owner, connection, ticket);
        if (cleanup != null) {
            if (!"release".equals(operation)) throw new IllegalArgumentException("Invalid cleanup completion.");
            recoveryCleanups.remove(ticket);
            return view(state(connection));
        }
        Lease lease = lease(owner, connection, ticket);
        try {
            if (lease.fetchTicket != null && !validFetch(owner, connection, lease.fetchTicket))
                throw new IllegalStateException("Account fetch superseded.");
            Map<String, String> state = state(connection);
            if ("failPairedSelection".equals(operation)) {
                if (lease.pairedGeneration == null)
                    throw new IllegalArgumentException("Invalid paired selection failure.");
                if (liveCurrent(lease.pairedGeneration) && reconnectSelection(state, lease.pairedExpected)
                        && lease.pairedActivity.getAsBoolean()) {
                    fenceCredential(connection, readAll());
                    pairedSelectionFailures.computeIfAbsent(connection, ignored -> unique());
                }
            } else if ("activate".equals(operation)) {
                if (lease.slot == null || identity == null || identity.length() != 64)
                    throw new IllegalArgumentException("Invalid credential identity.");
                boolean replacement = "replaceSelection".equals(lease.action);
                boolean paired = lease.pairedGeneration != null;
                if (paired ? snapshot == null || generatedAt == null : snapshot != null || generatedAt != null)
                    throw new IllegalArgumentException("Invalid first snapshot.");
                if (paired && !reconnectSelection(state, lease.pairedExpected))
                    throw new IllegalStateException("Credential selection superseded.");
                if (replacement) {
                    deleteCredential(connection, state);
                } else if (("refresh".equals(lease.action) || "active".equals(state.get("mode"))) && !identity.equals(state.get("identity"))) {
                    barrier(state, "deleted"); retire(state, state.get("slot"));
                    state.remove("slot"); state.remove("identity"); removeBackup(state); persist(connection, state);
                    throw new IllegalStateException("Credential identity changed.");
                }
                if ("migration".equals(state.get("mode"))) state.put("backupKey", legacyKey(connection));
                if ("complete".equals(lease.action) || "refresh".equals(lease.action)) {
                    retire(state, state.get("backupKey")); removeBackup(state);
                }
                retire(state, state.get("slot"));
                state.put("slot", lease.slot); state.put("identity", identity);
                state.put("revision", unique()); state.put("mode", "active"); bindBackup(state);
                if (replacement || "complete".equals(lease.action) || !state.containsKey("committedConnection"))
                    state.put("committedConnection", unique());
                state.remove("previousSlot"); state.remove("previousIdentity"); state.remove("previousMode"); state.remove("pendingSlot"); state.remove("previousBackupKey");
                if (paired) {
                    state.put("pairedSelection", "true");
                    putSnapshot(state, snapshot, generatedAt);
                    state.put("snapshotEra", "0");
                    state.put("snapshotClockAt", Long.toString(clock.getAsLong()));
                    if (!liveCurrent(lease.pairedGeneration) || !lease.pairedActivity.getAsBoolean())
                        return Collections.singletonMap("activityRetired", true);
                    persistPairedSelection(connection, state);
                    unpersistedStaleRows.remove(connection);
                    Map<String, Object> result = view(state);
                    result.put("rowId", snapshotRowId(connection, state));
                    return result;
                }
                if (!"read".equals(lease.action)) state.remove("pairedSelection");
                persist(connection, state);
            } else if ("missing".equals(operation) || ("confirm".equals(operation) && !identity.equals(state.get("identity")))) {
                retire(state, state.get("slot")); barrier(state, "deleted");
                state.remove("slot"); state.remove("identity"); removeBackup(state); persist(connection, state);
            } else if ("confirm".equals(operation)) {
                if (!state.containsKey("committedConnection")) {
                    state.put("committedConnection", unique()); persistNotice(connection, state);
                }
                selectionReadExclusions.remove(connection);
            } else if (!"release".equals(operation)) {
                throw new IllegalArgumentException("Invalid credential completion.");
            }
            return view(state);
        } finally { releaseCredentialLease(lease); }
    }
    private void releaseCredentialLease(Lease lease) {
        leases.remove(lease.connection);
        // A waiting switch takes precedence over the next scoped transaction.
        if (lease.scoped) advanceModeSwitch();
        next(lease.connection);
    }
    public synchronized void queueLegacyCleanup(String owner, String connection, String ticket) {
        lease(owner, connection, ticket);
        if (!"anthropic.plan".equals(connection) && !"openai.plan".equals(connection))
            throw new IllegalArgumentException("Invalid legacy cleanup.");
        Map<String, String> state = state(connection);
        if (!state.containsKey("generation")) barrier(state, "legacy");
        retire(state, "wardpulse." + connection + ".secret");
        Map<String, String> all = new LinkedHashMap<>(readAll()); String prefix = connection + ".";
        state.forEach((key, value) -> all.put(prefix + key, value));
        if (!commit(all)) throw new IllegalStateException("Cleanup storage failed.");
    }
    public synchronized boolean acknowledgeCleanup(String owner, String connection, String ticket, List<String> cleaned) {
        Lease recovery = recoveryCleanup(owner, connection, ticket);
        Lease lease = recovery == null ? lease(owner, connection, ticket) : leases.get(connection);
        Map<String, String> state = state(connection);
        List<String> slots = retired(state);
        slots.removeIf(slot -> cleaned.contains(slot) && (recovery == null || recovery.cleanupSlots.contains(slot))
            && canCleanSlot(connection, state, lease, slot));
        state.put("retired", joinSlots(slots));
        Map<String, String> all = new LinkedHashMap<>(readAll());
        all.put(connection + ".retired", state.get("retired"));
        return commit(all);
    }
    private boolean canCleanSlot(String connection, Map<String, String> state, Lease lease, String slot) {
        return !slot.equals(state.get("slot")) && !slot.equals(state.get("previousSlot"))
            && !slot.equals(state.get("pendingSlot")) && (lease == null || !slot.equals(lease.slot))
            && !slot.equals(state.get("previousBackupKey")) && !abandonedSlots.contains(slot)
            && !(slot.equals(state.get("backupKey")) && validBackup(state, connection))
            && !(slot.equals(legacyKey(connection)) && ("legacy".equals(state.get("mode"))
                || "migration".equals(state.get("mode")) || "legacy".equals(state.get("previousMode"))));
    }
    public synchronized String beginRecoveryPreferenceWrite(String owner) {
        String token = UUID.randomUUID().toString();
        recoveryPreferenceWrites.put(token, owner);
        recoveryPreferenceRevision++;
        return token;
    }
    public synchronized void finishRecoveryPreferenceWrite(String owner, String token) {
        if (!owner.equals(recoveryPreferenceWrites.get(token))) return;
        recoveryPreferenceWrites.remove(token);
        recoveryPreferenceRevision++;
    }
    /** Null while a save is in flight: its outcome is not yet readable. */
    public synchronized Long readRecoveryPreferenceRevision() {
        return recoveryPreferenceWrites.isEmpty() ? recoveryPreferenceRevision : null;
    }
    public synchronized boolean recoveryDeliveryCurrent(long revision, Long generation) {
        return recoveryPreferenceWrites.isEmpty() && recoveryPreferenceRevision == revision && liveCurrent(generation);
    }
    public synchronized String beginSurfaceSettingsWrite(String owner) {
        return beginSurfaceSettingsWrite(owner, true);
    }
    /**
     * Begins a settings save, retiring every launcher read tagged before it. One that leaves the
     * watch summary's content alone ([watch] false) keeps the authority of watch input built
     * under any revision since the last save that may change it, in flight and once it settles.
     */
    public synchronized String beginSurfaceSettingsWrite(String owner, boolean watch) {
        String token = unique();
        surfaceSettingsWrites.put(token, new SettingsWrite(owner, watch));
        surfaceSettingsRevision++;
        if (watch) watchSettingsFloor = surfaceSettingsRevision;
        return token;
    }
    /** The settled revision after this save, or null while another save is in flight. */
    public synchronized Long finishSurfaceSettingsWrite(String owner, String token) {
        SettingsWrite write = surfaceSettingsWrites.get(token);
        if (write != null && write.owner.equals(owner)) {
            surfaceSettingsWrites.remove(token);
            surfaceSettingsRevision++;
        }
        if (!surfaceSettingsWrites.isEmpty()) return null;
        surfaceSettingsSettled = surfaceSettingsRevision;
        return surfaceSettingsRevision;
    }
    /** Whether watch input built under settled [settingsRevision] still holds; launcher-only saves keep it. */
    private boolean watchSettingsCurrent(long settingsRevision) {
        return settingsRevision >= watchSettingsFloor && settingsRevision <= surfaceSettingsSettled;
    }
    /**
     * Starts a load before it reads settings or provider data: its ordinal, the settled settings
     * revision (null while a save is in flight) and the committed launcher publication it observes.
     * [committed] reads the stored ticket, so the order survives process death.
     */
    public synchronized Map<String, Object> beginWidgetLoad(LongSupplier committed) {
        long observed = committed.getAsLong();
        widgetIssued = Math.max(widgetIssued, observed);
        Map<String, Object> view = new LinkedHashMap<>();
        view.put("load", ++snapshotLoads);
        view.put("settingsRevision", surfaceSettingsWrites.isEmpty() ? surfaceSettingsRevision : null);
        view.put("observed", observed);
        return view;
    }
    /**
     * Records [load]'s source-validated snapshot as the shared accepted input, whether or not a
     * surface publishes it. False when a newer load was accepted or its source is retired.
     */
    public synchronized boolean acceptSnapshotLoad(long load, Long generation,
            Map<String, Map<String, String>> versions, Map<String, Long> attemptClockEras,
            Map<String, ? extends Map<String, ?>> payloadOrders, Map<String, String> emptyCacheOrders) {
        return acceptSnapshotLoad(load, generation, versions, attemptClockEras, payloadOrders, emptyCacheOrders,
            () -> true);
    }
    /**
     * As above; [retire] durably records, under this lock and before the acceptance is visible,
     * that stored rows committed under an older load lost their first-delivery authority, so a
     * restart cannot renew them. False, without accepting, when it cannot confirm that record.
     */
    public synchronized boolean acceptSnapshotLoad(long load, Long generation,
            Map<String, Map<String, String>> versions, Map<String, Long> attemptClockEras,
            Map<String, ? extends Map<String, ?>> payloadOrders, Map<String, String> emptyCacheOrders,
            BooleanSupplier retire) {
        if (load < acceptedSnapshotLoad || load > snapshotLoads || !surfaceCurrent(generation, null,
                new WidgetSelection(versions, attemptClockEras, payloadOrders, emptyCacheOrders))) {
            return false;
        }
        if ((widgetDelivery == null || !Objects.equals(widgetDelivery.authority.load, load))
                && !retire.getAsBoolean()) {
            return false;
        }
        acceptedSnapshotLoad = load;
        return true;
    }
    /**
     * A launcher ticket for the accepted [load], or null when a newer load was accepted, a
     * settings save retired [settingsRevision], its mode generation changed or its selection is
     * stale. The accepted load can take fresh tickets for the same snapshot without loading again.
     */
    public synchronized Long issueWidgetPublication(String owner, long load, Long generation,
            long settingsRevision, long committed, Map<String, Map<String, String>> versions,
            Map<String, Long> attemptClockEras, Map<String, ? extends Map<String, ?>> payloadOrders,
            Map<String, String> emptyCacheOrders) {
        WidgetSelection selection = new WidgetSelection(versions, attemptClockEras, payloadOrders, emptyCacheOrders);
        if (load != acceptedSnapshotLoad || !surfaceCurrent(generation, settingsRevision, selection)) return null;
        widgetIssued = Math.max(widgetIssued, committed) + 1;
        widgetPending = new WidgetTicket(owner, widgetIssued, load, generation, settingsRevision, selection);
        return widgetIssued;
    }
    /** The newest ticket for a publication without a load, such as a fixture write. */
    public synchronized long reserveWidgetPublication(String owner, long committed) {
        widgetIssued = Math.max(widgetIssued, committed) + 1;
        widgetPending = new WidgetTicket(owner, widgetIssued, null, null, null, null);
        return widgetIssued;
    }
    /**
     * Runs [commit] only for the newest pending ticket while everything it was issued against is
     * still current: accepted load, mode generation, settings revision and selection. Null when
     * superseded or retired; either way the ticket is spent.
     */
    public synchronized Boolean commitWidgetPublication(long ticket, Long generation, BooleanSupplier commit) {
        WidgetTicket pending = widgetPending;
        if (pending == null || pending.ticket != ticket) return null;
        widgetPending = null;
        if (generation != null && !operationCurrent(generation)) return null;
        if (pending.load != null && (pending.load != acceptedSnapshotLoad
                || !surfaceCurrent(pending.generation, pending.settingsRevision, pending.selection))) return null;
        // Even a failed disk commit leaves these rows in memory, so their delivery keeps this authority.
        widgetDelivery = pending.load == null ? null : new WidgetDelivery(pending, ticket);
        return commit.getAsBoolean();
    }
    /** Spends [owner]'s pending [ticket] when its publication exits before the commit attempt. */
    public synchronized void retireWidgetPublication(String owner, long ticket) {
        if (widgetPending != null && widgetPending.ticket == ticket && widgetPending.owner.equals(owner)) {
            widgetPending = null;
        }
    }
    /**
     * Marks the rows a failed load [observed] stale under a fresh ticket, so an older redraw cannot
     * hide the flag. Null when those rows were replaced, a newer publication is pending or [mark]
     * found no rows. [committed] reads the stored ticket under this lock.
     */
    public synchronized Boolean markWidgetStale(long observed, Long generation, LongSupplier committed,
            LongFunction<Boolean> mark) {
        long stored = committed.getAsLong();
        widgetIssued = Math.max(widgetIssued, stored);
        if (observed != stored || widgetPending != null
                || (generation != null && !operationCurrent(generation))) return null;
        Boolean marked = mark.apply(widgetIssued + 1);
        if (marked != null) {
            widgetIssued++;
            // The flag-only write keeps the rows, and their delivery authority, under the new ticket.
            if (widgetDelivery != null && widgetDelivery.sequence == stored) widgetDelivery.sequence = widgetIssued;
        }
        return marked;
    }
    private boolean surfaceCurrent(Long generation, Long settingsRevision, WidgetSelection selection) {
        return (generation == null || operationCurrent(generation))
            && (settingsRevision == null
                || (surfaceSettingsWrites.isEmpty() && settingsRevision == surfaceSettingsRevision))
            && (selection == null || selection.versions == null || validAll(selection.versions,
                selection.attemptClockEras, selection.payloadOrders, selection.emptyCacheOrders));
    }
    public synchronized List<String> readUnrecordedRecoveries() { return new ArrayList<>(unrecordedRecoveries); }
    public synchronized void recordUnrecordedRecoveries(List<String> occurrences) { unrecordedRecoveries.addAll(occurrences); }
    public synchronized void forgetUnrecordedRecoveries(List<String> occurrences) { unrecordedRecoveries.removeAll(occurrences); }
    public synchronized void detach(String owner) {
        // A detached engine's save can no longer finish; its outcome is unknown.
        if (recoveryPreferenceWrites.values().removeIf(owner::equals)) recoveryPreferenceRevision++;
        // Only one that may change the watch summary's content retires watch input.
        boolean watch = surfaceSettingsWrites.values().stream()
            .anyMatch(write -> write.owner.equals(owner) && write.watch);
        if (surfaceSettingsWrites.values().removeIf(write -> write.owner.equals(owner))) {
            surfaceSettingsRevision++;
            if (watch) watchSettingsFloor = surfaceSettingsRevision;
            if (surfaceSettingsWrites.isEmpty()) surfaceSettingsSettled = surfaceSettingsRevision;
        }
        // A detached engine can no longer commit its pending ticket.
        if (widgetPending != null && widgetPending.owner.equals(owner)) widgetPending = null;
        modeAdmissions.removeIf(request -> request.owner.equals(owner));
        modeImports.removeIf(request -> request.owner.equals(owner));
        if (activeModeImport != null && activeModeImport.owner.equals(owner)) {
            activeModeImport = null;
            advanceModeImport();
        }
        modeSwitches.removeIf(request -> request.owner.equals(owner));
        // A detached engine's sent OAuth refresh can no longer store its rotation.
        modeLeases.values().removeIf(lease -> {
            if (!lease.owner.equals(owner)) return false;
            if (lease.settlement) unresolvedModeEffect = true;
            return true;
        });
        advanceModeSwitch();
        for (ArrayDeque<FetchPending> queue : fetchQueues.values()) queue.removeIf(pending -> pending.owner.equals(owner));
        for (String connection : new ArrayList<>(fetches.keySet())) {
            FetchLease lease = fetches.get(connection);
            if (lease.owner.equals(owner)) releaseFetch(owner, connection, lease.ticket);
        }
        for (ArrayDeque<Pending> queue : queues.values()) queue.removeIf(pending -> pending.owner.equals(owner));
        recoveryCleanups.values().removeIf(cleanup -> cleanup.owner.equals(owner));
        for (String connection : new ArrayList<>(leases.keySet())) {
            Lease lease = leases.get(connection);
            if (!lease.owner.equals(owner)) continue;
            if (lease.slot != null) abandonedSlots.add(lease.slot);
            // Deletion is already durable. A replacement has only reserved its cleanup slot.
            if (!Arrays.asList("read", "delete", "rejectDelete", "retireClaudePlan", "replaceSelection").contains(lease.action)) {
                try {
                    Map<String, String> state = state(connection);
                    retire(state, state.get("slot")); barrier(state, "pending");
                    state.remove("slot"); state.remove("identity");
                    state.remove("previousSlot"); state.remove("previousIdentity"); state.remove("previousMode"); state.remove("pendingSlot"); persist(connection, state);
                } catch (Exception ignored) { fenced.add(connection); }
            }
            releaseCredentialLease(lease);
        }
    }
    public synchronized boolean valid(String connection, Map<String, String> expected) {
        return !fenced.contains(connection) && same(state(connection), expected, false);
    }
    public synchronized boolean validAll(Map<String, Map<String, String>> versions) {
        return validAll(versions, Collections.emptyMap(), Collections.emptyMap(), Collections.emptyMap());
    }
    /**
     * Also admits a recovery post, when {@code recoveryPreferenceRevision} is given: the saved
     * choice must be settled at that revision and {@code recoveryModeGeneration}, if given, the
     * Live generation with admission open.
     */
    public synchronized boolean validAll(Map<String, Map<String, String>> versions,
            Map<String, Long> attemptClockEras, Map<String, ? extends Map<String, ?>> payloadOrders,
            Map<String, String> emptyCacheOrders, Long recoveryPreferenceRevision, Long recoveryModeGeneration) {
        if (recoveryPreferenceRevision != null
                && !recoveryDeliveryCurrent(recoveryPreferenceRevision, recoveryModeGeneration)) return false;
        return validAll(versions, attemptClockEras, payloadOrders, emptyCacheOrders);
    }
    public synchronized boolean validAll(Map<String, Map<String, String>> versions,
            Map<String, Long> attemptClockEras, Map<String, ? extends Map<String, ?>> payloadOrders,
            Map<String, String> emptyCacheOrders) {
        if (!versions.keySet().containsAll(attemptClockEras.keySet())
                || !versions.keySet().containsAll(payloadOrders.keySet())
                || !versions.keySet().containsAll(emptyCacheOrders.keySet())) return false;
        for (Map.Entry<String, Map<String, String>> entry : versions.entrySet()) {
            String connection = entry.getKey();
            Map<String, String> expected = entry.getValue();
            if (expected == null || expected.containsKey("conflict")) return false;
            try {
                Long attemptEra = attemptClockEras.get(connection);
                Map<String, ?> payload = payloadOrders.get(connection);
                String emptyOrder = emptyCacheOrders.get(connection);
                boolean storageFenced = fenced.contains(connection);
                String absentRead = expected.get("absentRead");
                if (storageFenced || (absentRead != null && !"true".equals(absentRead))) {
                    Map<String, String> exclusion = storageFenced
                        ? pairedSelectionExclusion(connection, null)
                        : selectionReadExclusion(connection, state(connection));
                    if (attemptEra != null || payload != null || emptyOrder != null
                            || !expected.equals(exclusion)) return false;
                    continue;
                }
                Map<String, String> state = state(connection);
                if (!expected.containsKey("absentRead")) {
                    if (!same(state, expected, false)) return false;
                    if (attemptEra != null || payload != null || emptyOrder != null) {
                        Long confirmed = confirmedEra(state);
                        Long floor = minimumEra(connection, state, confirmed);
                        if (attemptEra != null) {
                            Long writeFloor = writeMinimumEra(connection, state, confirmed);
                            if (writeFloor != null && attemptEra < writeFloor) return false;
                        }
                        if (payload != null) {
                            Object eraValue = payload.get("era"), timeValue = payload.get("generatedAt");
                            if (!(eraValue instanceof Number) || !(timeValue instanceof Number)) return false;
                            Number era = (Number) eraValue, generatedAt = (Number) timeValue;
                            long payloadEra = era.longValue();
                            if (floor != null && payloadEra < floor) return false;
                            if (payload.containsKey("rowId") && (!hasSnapshot(state)
                                    || !snapshotRowId(connection, state).equals(payload.get("rowId")))) return false;
                            // Legacy rows compare by timestamp with unstamped live data.
                            long confirmedOrder = confirmed == null ? 0L : confirmed;
                            boolean comparable = confirmedOrder == payloadEra || (confirmed == null && payloadEra == -1L);
                            if (hasSnapshot(state) && comparable
                                    && snapshotMicros(state) > generatedAt.longValue()) return false;
                        }
                        if (emptyOrder != null && !emptyOrder.equals(cacheOrder(connection, state, floor))) return false;
                    }
                    continue;
                }
                if (attemptEra != null || payload != null || emptyOrder != null || !"true".equals(expected.get("absentRead"))
                        || expected.size() != 4) return false;
                if (!"deleted".equals(state.get("mode")) || state.containsKey("slot")
                        || state.containsKey("identity")) return false;
                for (String key : Arrays.asList("generation", "revision", "epoch")) {
                    String value = expected.get(key);
                    if (value == null || value.trim().isEmpty() || !value.equals(state.get(key))) return false;
                }
            } catch (IllegalArgumentException | IllegalStateException unavailable) { return false; }
        }
        return true;
    }
    public synchronized String readSnapshot(String connection, Map<String, String> expected) {
        return (String) readSnapshotPair(connection, expected).get("snapshot");
    }
    public synchronized Map<String, Object> readSnapshotPair(String connection, Map<String, String> expected) {
        return readSnapshotPair(connection, expected, false);
    }
    public synchronized Map<String, Object> readSnapshotPair(String connection, Map<String, String> expected,
            boolean forSelection) {
        return readSnapshotPair(connection, expected, forSelection, null);
    }
    public synchronized Map<String, Object> readSnapshotPair(String connection, Map<String, String> expected,
            boolean forSelection, Long generation) {
        // A regular read can also purge an unsupported payload and advance its epoch.
        if (!liveCurrent(generation) || !valid(connection, expected)) return Collections.singletonMap("valid", false);
        Map<String, String> state = state(connection);
        // Selection must see the floor without attempting another storage write.
        if (!forSelection && state.containsKey("snapshot") && !"1".equals(state.get("snapshotVersion"))) {
            clearSnapshot(connection, expected);
            return Collections.singletonMap("valid", false);
        }
        Long confirmedEra = confirmedEra(state);
        Long floor = minimumEra(connection, state, confirmedEra);
        Map<String, Object> result = new LinkedHashMap<>();
        result.put("valid", true);
        result.put("minimumEra", floor);
        result.put("order", cacheOrder(connection, state, floor));
        if (hasSnapshot(state)) {
            result.put("snapshot", state.get("snapshot"));
            result.put("rowId", snapshotRowId(connection, state));
            result.put("stale", snapshotStale(connection, state));
            if (confirmedEra != null) result.put("era", confirmedEra);
            result.put("legacyTimestamp", !"microseconds".equals(state.get("snapshotTimeUnit")));
        }
        return result;
    }
    private static boolean hasSnapshot(Map<String, String> state) {
        return "1".equals(state.get("snapshotVersion")) && state.containsKey("snapshot");
    }
    private String cacheOrder(String connection, Map<String, String> state, Long floor) {
        // A write replaces the payload identity even at an equal timestamp.
        // Upgrading timestamp precision leaves the confirmed payload in place.
        return floor + ":" + (hasSnapshot(state) ? snapshotRowId(connection, state) : "none");
    }
    private String snapshotRowId(String connection, Map<String, String> state) {
        return state.getOrDefault("snapshotWriteId", "legacy") + (snapshotStale(connection, state) ? ".stale" : "");
    }
    private boolean snapshotStale(String connection, Map<String, String> state) {
        String row = state.get("snapshotWriteId");
        return "true".equals(state.get("snapshotStale"))
            || (row != null && row.equals(unpersistedStaleRows.get(connection)));
    }

    /** A failed attempt can mark its retained row without fencing earlier readings. */
    public synchronized void markSnapshotStale(String owner, String connection, Map<String, String> expected,
            String stamp, Long generation, String retainedRow) {
        if (!liveCurrent(generation) || !valid(connection, expected)) return;
        Map<String, String> state = state(connection);
        String row = state.get("snapshotWriteId");
        if (row == null || !hasSnapshot(state) || !retainedRow.equals(snapshotRowId(connection, state))) return;
        Long era = stampedEra(owner, connection, state, stamp, null);
        Long floor = writeMinimumEra(connection, state, confirmedEra(state));
        FetchLease fetch = fetches.get(connection);
        if (era == null || (floor != null && era < floor) || fetch == null || !owner.equals(fetch.owner)
                || !stamp.equals(fetchStamp(owner, connection, fetch.ticket, state, fetch.era, fetch.generation))) return;
        state.put("snapshotStale", "true");
        unpersistedStaleRows.put(connection, row);
        if (commitSnapshot(connection, state, false)) unpersistedStaleRows.remove(connection);
    }
    public synchronized boolean writeSnapshot(String connection, Map<String, String> expected, String snapshot, long generatedAt) {
        return "stored".equals(writeSnapshotOrdered(null, connection, expected, snapshot, generatedAt, null).get("status"));
    }
    public synchronized Map<String, Object> writeSnapshotOrdered(String owner, String connection, Map<String, String> expected,
            String snapshot, long generatedAt, String stamp) {
        return writeSnapshotOrdered(owner, connection, expected, snapshot, generatedAt, stamp, null);
    }
    public synchronized Map<String, Object> writeSnapshotOrdered(String owner, String connection, Map<String, String> expected,
            String snapshot, long generatedAt, String stamp, Long generation) {
        return writeSnapshotOrdered(owner, connection, expected, snapshot, generatedAt, stamp, generation, null);
    }
    public synchronized Map<String, Object> writeSnapshotOrdered(String owner, String connection, Map<String, String> expected,
            String snapshot, long generatedAt, String stamp, Long generation, BooleanSupplier selectionActivity) {
        if (!liveCurrent(generation) || !valid(connection, expected)) return writeResult("superseded", null);
        Map<String, String> state = state(connection);
        if (selectionActivity != null && (stamp == null || generation == null || !same(state, expected, true)))
            return writeResult("superseded", null);
        Long confirmedEra = confirmedEra(state);
        Long minimumEra = minimumEra(connection, state, confirmedEra);
        Long writeFloor = writeMinimumEra(connection, state, confirmedEra);
        if (snapshot == null) return writeResult("superseded", minimumEra);
        Long era = null;
        ClockOrder order = null;
        if (stamp != null) {
            era = stampedEra(owner, connection, state, stamp, selectionActivity == null ? null : generation);
            if (era == null || (writeFloor != null && era < writeFloor))
                return writeResult("superseded", minimumEra);
            order = clockOrder(connection, state);
            if (!order.references.containsKey(era)) return writeResult("superseded", minimumEra);
        } else if (writeFloor != null) {
            return writeResult("superseded", minimumEra);
        }
        if (selectionActivity != null && !selectionActivity.getAsBoolean())
            return Collections.singletonMap("activityRetired", true);
        if (order != null) {
            // Advance before attempting storage. A failed commit cannot let
            // an earlier era publish a successful result later.
            order.fence(era);
            if (selectionActivity == null) {
                order.publishedMinimumEra = era;
                minimumEra = era;
            }
            order.observe(era, generatedAt / 1000L);
        }
        long oldEra = confirmedEra == null ? 0L : confirmedEra;
        if ((era == null ? 0L : era) == oldEra && generatedAt < snapshotMicros(state))
            return writeResult("older", minimumEra);
        putSnapshot(state, snapshot, generatedAt);
        if (order != null) {
            state.put("snapshotEra", Long.toString(era));
            state.put("snapshotClockAt", Long.toString(order.references.get(era)));
        }
        // Payload persistence is best effort and must not fence valid credentials.
        if (!commitSnapshot(connection, state, era != null)) return writeResult("storageFailure", minimumEra);
        if (order != null) {
            order.publishedMinimumEra = era;
            minimumEra = era;
        }
        unpersistedStaleRows.remove(connection);
        if (era == null) observeLegacyTimestamp(connection, state, generatedAt);
        Map<String, Object> result = writeResult("stored", minimumEra);
        result.put("rowId", snapshotRowId(connection, state));
        return result;
    }
    private static void putSnapshot(Map<String, String> state, String snapshot, long generatedAt) {
        state.put("snapshot", snapshot);
        state.put("snapshotWriteId", unique());
        state.remove("snapshotStale");
        state.put("snapshotAt", Long.toString(generatedAt));
        state.put("snapshotVersion", "1");
        state.put("snapshotTimeUnit", "microseconds");
    }
    private static Map<String, Object> writeResult(String status, Long minimumEra) {
        Map<String, Object> result = new LinkedHashMap<>();
        result.put("status", status);
        result.put("minimumEra", minimumEra);
        return result;
    }
    private static Long confirmedEra(Map<String, String> state) {
        Long era = snapshotNumber(state.get("snapshotEra"));
        return era != null && era >= 0 ? era : null;
    }
    private static Long snapshotNumber(String value) {
        if (value == null) return null;
        try { return Long.valueOf(value); }
        catch (NumberFormatException invalid) { return null; }
    }
    private Long minimumEra(String connection, Map<String, String> state, Long confirmedEra) {
        ClockOrder order = clockOrders.get(connection);
        return order != null && same(state, order.version, false) ? order.publishedMinimumEra : confirmedEra;
    }
    private Long writeMinimumEra(String connection, Map<String, String> state, Long confirmedEra) {
        ClockOrder order = clockOrders.get(connection);
        return order != null && same(state, order.version, false) ? order.writeMinimumEra : confirmedEra;
    }
    private ClockOrder clockOrder(String connection, Map<String, String> state) {
        ClockOrder order = clockOrders.get(connection);
        if (order == null || !same(state, order.version, false)) {
            order = new ClockOrder(state);
            clockOrders.put(connection, order);
        }
        return order;
    }
    private static long snapshotMicros(Map<String, String> state) {
        try {
            String timestamp = state.get("snapshotAt");
            if (timestamp == null) return Long.MIN_VALUE;
            long value = Long.parseLong(timestamp);
            return "microseconds".equals(state.get("snapshotTimeUnit")) ? value : Math.multiplyExact(value, 1000L);
        } catch (NumberFormatException | ArithmeticException invalid) { return Long.MIN_VALUE; }
    }
    private void observeLegacyTimestamp(String connection, Map<String, String> state, long generatedAt) {
        ClockOrder order = clockOrders.get(connection);
        if (order != null && same(state, order.version, false)) order.observe(0L, generatedAt / 1000L);
    }
    private boolean commitSnapshot(String connection, Map<String, String> state, boolean verifiedLiveReport) {
        Map<String, String> all = readAll();
        String prefix = connection + ".";
        for (String key : SNAPSHOT_KEYS) {
            if (state.containsKey(key)) all.put(prefix + key, state.get(key));
            else all.remove(prefix + key);
        }
        all.put(prefix + "epoch", state.get("epoch"));
        String committed = state.get("committedConnection");
        String event = state.get("rejectionEvent");
        if (verifiedLiveReport && committed != null && event != null && !committed.equals(event)
                && "false".equals(state.get("rejectionDismissed"))) {
            all.put(prefix + "rejectionDismissed", "true");
        }
        return commit(all);
    }
    /** Upgrade legacy millisecond ordering without rewriting or racing a newer payload. */
    public synchronized boolean upgradeSnapshotTimestamp(String connection, Map<String, String> expected, String snapshot, long generatedAt) {
        return upgradeSnapshotTimestamp(connection, expected, snapshot, generatedAt, null);
    }
    public synchronized boolean upgradeSnapshotTimestamp(String connection, Map<String, String> expected, String snapshot,
            long generatedAt, Long generation) {
        if (!liveCurrent(generation) || !valid(connection, expected)) return false;
        Map<String, String> state = state(connection);
        if (!snapshot.equals(state.get("snapshot"))) return false;
        if ("microseconds".equals(state.get("snapshotTimeUnit"))) return true;
        state.put("snapshotAt", Long.toString(generatedAt)); state.put("snapshotTimeUnit", "microseconds");
        if (!commitSnapshot(connection, state, false)) return false;
        if (confirmedEra(state) == null) observeLegacyTimestamp(connection, state, generatedAt);
        return true;
    }
    public synchronized void clearSnapshot(String connection, Map<String, String> expected) {
        clearSnapshot(connection, expected, null);
    }
    public synchronized void clearSnapshot(String connection, Map<String, String> expected, Long generation) {
        if (!liveCurrent(generation) || pairedSelectionFailures.containsKey(connection)) return;
        Map<String, String> state = state(connection);
        if (expected != null && !same(state, expected, false)) return;
        if ("legacy".equals(state.get("mode"))) return;
        state.put("epoch", unique());
        SNAPSHOT_KEYS.forEach(state::remove);
        if (!commitSnapshot(connection, state, false)) throw new IllegalStateException("Snapshot storage failed.");
        selectionReadExclusions.remove(connection);
        Map<String, String> prior = failedCommitPriorState.get(connection);
        if (prior != null) {
            // Keep a successful cache clear when the credential remains fenced.
            prior.put("epoch", state.get("epoch"));
            SNAPSHOT_KEYS.forEach(prior::remove);
        }
        clockOrders.remove(connection);
    }
    private static final class ClockOrder {
        final Map<String, String> version = new HashMap<>();
        // A released fetch can still finish in an earlier era until a newer
        // candidate advances the write floor.
        final Map<Long, Long> references = new HashMap<>();
        long era;
        Long writeMinimumEra;
        // An unsuccessful foreground selection write cannot retire the confirmed row.
        Long publishedMinimumEra;
        ClockOrder(Map<String, String> state) {
            for (String key : Arrays.asList("generation", "identity", "epoch")) version.put(key, state.get(key));
            writeMinimumEra = confirmedEra(state);
            publishedMinimumEra = writeMinimumEra;
            era = writeMinimumEra == null ? 0L : writeMinimumEra;
            long micros = snapshotMicros(state);
            long millis = micros == Long.MIN_VALUE ? Long.MIN_VALUE : micros / 1000L;
            Long reference = writeMinimumEra == null ? null : snapshotNumber(state.get("snapshotClockAt"));
            references.put(era, reference == null ? millis : Math.max(reference, millis));
        }
        long admit(long now) {
            if (now < references.get(era)) era = Math.incrementExact(era);
            references.put(era, now);
            return era;
        }
        void observe(long observedEra, long sample) {
            references.computeIfPresent(observedEra, (ignored, previous) -> Math.max(previous, sample));
        }
        void fence(long candidateEra) {
            writeMinimumEra = candidateEra;
            references.keySet().removeIf(prior -> prior < candidateEra);
        }
    }
    private static final class FetchLease {
        final String owner, ticket; final Long generation;
        ClockOrder order;
        long era;
        FetchLease(String owner, String ticket, Long generation) {
            this.owner = owner; this.ticket = ticket; this.generation = generation;
        }
    }
    private static final class FetchPending {
        final String owner, connection; final Long generation; final Consumer<Map<String, Object>> success;
        final Consumer<Exception> failure;
        FetchPending(String owner, String connection, Long generation, Consumer<Map<String, Object>> success,
                Consumer<Exception> failure) {
            this.owner = owner; this.connection = connection; this.generation = generation; this.success = success;
            this.failure = failure;
        }
    }
    private static final class ModeImport {
        final String owner;
        final String token = unique();
        final Consumer<String> ready;
        final Consumer<Exception> failure;
        ModeImport(String owner, Consumer<String> ready, Consumer<Exception> failure) {
            this.owner = owner; this.ready = ready; this.failure = failure;
        }
    }

    /** A settings save in flight: its engine, and whether it may change watch content. */
    private static final class SettingsWrite {
        final String owner;
        final boolean watch;
        SettingsWrite(String owner, boolean watch) {
            this.owner = owner; this.watch = watch;
        }
    }
    private static final class ModeLease {
        final String owner;
        final long generation;
        final boolean settlement;
        ModeLease(String owner, long generation, boolean settlement) {
            this.owner = owner; this.generation = generation; this.settlement = settlement;
        }
    }
    private static final class ModeAdmission {
        final String owner;
        final Consumer<Map<String, Object>> success;
        final Consumer<Exception> failure;
        ModeAdmission(String owner, Consumer<Map<String, Object>> success, Consumer<Exception> failure) {
            this.owner = owner; this.success = success; this.failure = failure;
        }
    }

    private static final class ModeSwitch {
        final String owner, mode; final Consumer<Map<String, Object>> success; final Consumer<Exception> failure;
        ModeSwitch(String owner, String mode, Consumer<Map<String, Object>> success, Consumer<Exception> failure) {
            this.owner = owner; this.mode = mode; this.success = success; this.failure = failure;
        }
    }
    /** Process-local mode storage for hosts without a durable mode backend. */
    private static final class MemoryBackend implements Backend {
        private Map<String, String> values = Collections.emptyMap();
        @Override public Map<String, String> read() { return values; }
        @Override public boolean commit(Map<String, String> next) { values = new LinkedHashMap<>(next); return true; }
    }
    private static final class WidgetSelection {
        final Map<String, Map<String, String>> versions;
        final Map<String, Long> attemptClockEras;
        final Map<String, ? extends Map<String, ?>> payloadOrders;
        final Map<String, String> emptyCacheOrders;
        WidgetSelection(Map<String, Map<String, String>> versions, Map<String, Long> attemptClockEras,
                Map<String, ? extends Map<String, ?>> payloadOrders, Map<String, String> emptyCacheOrders) {
            this.versions = versions; this.attemptClockEras = attemptClockEras;
            this.payloadOrders = payloadOrders; this.emptyCacheOrders = emptyCacheOrders;
        }
    }
    /** An issued launcher ticket and what it was issued against; a null load is unordered. */
    private static final class WidgetTicket {
        final String owner;
        final long ticket;
        final Long load, generation, settingsRevision;
        final WidgetSelection selection;
        WidgetTicket(String owner, long ticket, Long load, Long generation, Long settingsRevision,
                WidgetSelection selection) {
            this.owner = owner; this.ticket = ticket; this.load = load; this.generation = generation;
            this.settingsRevision = settingsRevision; this.selection = selection;
        }
    }
    /** The accepted load and settings revision a watch ticket was issued against. */
    private static final class WatchAuthority {
        // A newer accepted load that finds the published summary still valid adopts it.
        long load;
        final long settingsRevision;
        WatchAuthority(long load, long settingsRevision) { this.load = load; this.settingsRevision = settingsRevision; }
    }
    /** The authority committed launcher rows need for each widget's first delivery. */
    private static final class WidgetDelivery {
        final WidgetTicket authority;
        long sequence;
        WidgetDelivery(WidgetTicket authority, long sequence) { this.authority = authority; this.sequence = sequence; }
    }
    private static final class Lease {
        final String owner, connection, ticket, action, fetchTicket;
        final boolean scoped;
        String slot;
        List<String> cleanupSlots = Collections.emptyList();
        Long pairedGeneration;
        BooleanSupplier pairedActivity;
        Map<String, String> pairedExpected;
        Lease(String owner, String connection, String ticket, String action, String fetchTicket, boolean scoped) {
            this.owner = owner; this.connection = connection; this.ticket = ticket; this.action = action; this.fetchTicket = fetchTicket;
            this.scoped = scoped;
        }
    }
    private static final class Pending {
        final String owner, connection, action, fetchTicket, settlementLease; final Map<String, String> expected;
        final Long readGeneration;
        final BooleanSupplier activityCurrent;
        final Consumer<Map<String, Object>> success; final Consumer<Exception> failure;
        Pending(String owner, String connection, String action, Map<String, String> expected, String fetchTicket,
                Long readGeneration, String settlementLease, BooleanSupplier activityCurrent,
                Consumer<Map<String, Object>> success, Consumer<Exception> failure) {
            this.owner = owner; this.connection = connection; this.action = action; this.expected = expected; this.fetchTicket = fetchTicket;
            this.readGeneration = readGeneration; this.settlementLease = settlementLease;
            this.activityCurrent = activityCurrent;
            this.success = success; this.failure = failure;
        }
    }
}
