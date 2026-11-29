using System.Diagnostics;
using System.Security.Cryptography;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;

namespace PBZRogue.Runtime;

internal sealed record Checkpoint(string Directory, JsonObject State, JsonObject Manifest);

internal sealed class ProfileStore
{
    private static readonly Regex ProfileNamePattern = Pattern(@"\A(?:[0-9a-f]{32}|[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})\z");
    private static readonly Regex JobIdPattern = Pattern(@"\A[0-9]+-[0-9]+\z");
    private static readonly Regex ProbePattern = Pattern(@"\APBZRogueProbe_[0-9a-f]{32}\.sav\z");
    private static readonly Regex DeadPayloadPattern = Pattern(@"\A(?:pending-.*\.json|checkpoint\.json\.[0-9]+-[0-9]+|NativeSaveGames\.(?:previous|restore)-[0-9a-f]{32})\z");
    private static readonly Regex NativeSlotPattern = Pattern(@"\AManualSave[0-9]+\z");
    private static readonly Regex NativePathPattern = Pattern(@"\ANativeSaveGames/[A-Za-z0-9_./-]+\z");
    private static readonly Regex ContainerPattern = Pattern(@"\ANativeSaveGames/[A-Za-z0-9_/-]+/PBZSaveGame\.sav\z");
    private static readonly Regex HashPattern = Pattern(@"\A[0-9a-f]{64}\z");
    private static readonly string[] PreferenceNames = ["PBZSharedSetting.sav", "PBZLocalSetting.sav", "EnhancedInputUserSettings.sav"];
    private readonly string gameRoot;
    private readonly string originalUserRoot;

    public string RunsRoot { get; }

    public ProfileStore(string gameRoot)
    {
        this.gameRoot = Normalize(gameRoot);
        string local = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
        originalUserRoot = Normalize(Path.Combine(local, "ProjectPBZ"));
        RunsRoot = Normalize(Path.Combine(local, "PBZRogue", "Runs"));
        AssertNoReparsePoint(RunsRoot);
    }

    private static Regex Pattern(string pattern) => new(pattern, RegexOptions.IgnoreCase | RegexOptions.CultureInvariant | RegexOptions.NonBacktracking);
    internal static string Normalize(string path) => Path.TrimEndingDirectorySeparator(Path.GetFullPath(path));
    public static bool IsProfileName(string name) => ProfileNamePattern.IsMatch(name);
    internal static bool IsJobId(string? id) => id is not null && JobIdPattern.IsMatch(id);

    public void AssertProfile(string profile)
    {
        profile = Normalize(profile);
        AssertOutside(profile, gameRoot);
        AssertOutside(profile, originalUserRoot);
        AssertNoReparsePoint(profile);
        if (!string.Equals(Path.GetDirectoryName(profile), RunsRoot, StringComparison.OrdinalIgnoreCase) ||
            !IsProfileName(Path.GetFileName(profile)))
            throw new IOException("Profile must be a GUID directory directly under the isolated Runs namespace.");
    }

    private static void AssertOutside(string path, string root)
    {
        string prefix = Path.EndsInDirectorySeparator(root) ? root : root + Path.DirectorySeparatorChar;
        if (path.Equals(root, StringComparison.OrdinalIgnoreCase) || path.StartsWith(prefix, StringComparison.OrdinalIgnoreCase))
            throw new IOException($"Profile must be outside the original game's data: {root}");
    }

    public static void AssertNoReparsePoint(string path)
    {
        string? current = Normalize(path);
        while (!string.IsNullOrEmpty(current))
        {
            try
            {
                if ((File.GetAttributes(current) & FileAttributes.ReparsePoint) != 0)
                    throw new IOException($"Profile path traverses a reparse point: {current}");
            }
            catch (FileNotFoundException) { }
            catch (DirectoryNotFoundException) { }
            current = Path.GetDirectoryName(current);
        }
    }

    public FileStream Lock(string profile, Action? cancellation = null)
    {
        AssertProfile(profile);
        string path = Path.Combine(profile, ".save-operation.lock");
        var timer = Stopwatch.StartNew();
        while (true)
        {
            cancellation?.Invoke();
            AssertNoReparsePoint(path);
            if (Directory.Exists(path)) throw new IOException("The save operation lock must be a file.");
            try { return new FileStream(path, FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.None); }
            catch (IOException error) when ((error.HResult & 0xffff) is 32 or 33)
            {
                if (timer.Elapsed >= TimeSpan.FromSeconds(120))
                    throw new IOException($"Timed out waiting for the profile's save operation to finish: {profile}", error);
            }
            Thread.Sleep(100);
        }
    }

    public bool IsDead(string profile)
    {
        string marker = Path.Combine(profile, "run-dead");
        AssertNoReparsePoint(marker);
        if (Directory.Exists(marker)) throw new IOException("The run-dead marker must be a file.");
        return File.Exists(marker);
    }

    public void ClearDeadProfile(string profile, Action? cancellation = null)
    {
        using var handle = Lock(profile, cancellation);
        if (IsDead(profile)) RemoveDeadPayload(profile);
    }

    public void RemoveDeadPayload(string profile)
    {
        // The caller owns the lock; a rollback must not acquire it recursively.
        AssertProfile(profile);
        if (!IsDead(profile)) throw new IOException("Discard requires an existing run-dead marker.");
        foreach (string entry in Directory.EnumerateFileSystemEntries(profile))
        {
            string name = Path.GetFileName(entry);
            if (name.Equals("NativeSaveGames", StringComparison.OrdinalIgnoreCase))
            {
                AssertNoReparsePoint(entry);
                if (!Directory.Exists(entry)) throw new IOException("NativeSaveGames must be a directory.");
                foreach (string native in Directory.EnumerateFileSystemEntries(entry))
                {
                    AssertNoReparsePoint(native);
                    if (!Directory.Exists(native) && IsPreference(Path.GetFileName(native))) continue;
                    RemovePath(native);
                }
            }
            else if (name.Equals("checkpoint.json", StringComparison.OrdinalIgnoreCase) ||
                name.Equals("Checkpoints", StringComparison.OrdinalIgnoreCase) || DeadPayloadPattern.IsMatch(name))
                RemovePath(entry);
        }
        // Keep the profile, its creation time, tombstone, requests and receipts.
        // A newer dead attempt must continue to prevent fallback to older runs.
    }

    public static IEnumerable<string> SafeFiles(string directory)
    {
        AssertNoReparsePoint(directory);
        foreach (string entry in Directory.EnumerateFileSystemEntries(directory))
        {
            AssertNoReparsePoint(entry);
            if (Directory.Exists(entry))
            {
                foreach (string file in SafeFiles(entry)) yield return file;
            }
            else yield return entry;
        }
    }

    public static void RemovePath(string path)
    {
        AssertNoReparsePoint(path);
        if (Directory.Exists(path))
        {
            foreach (string entry in Directory.EnumerateFileSystemEntries(path)) RemovePath(entry);
            Directory.Delete(path);
        }
        else if (File.Exists(path)) File.Delete(path);
    }

    public static void WriteDurable(string path, byte[] bytes)
    {
        AssertNoReparsePoint(path);
        using var stream = new FileStream(path, FileMode.CreateNew, FileAccess.Write, FileShare.None);
        stream.Write(bytes);
        stream.Flush(flushToDisk: true);
    }

    private static void CopyDurable(string source, string destination)
    {
        AssertNoReparsePoint(source);
        AssertNoReparsePoint(destination);
        Directory.CreateDirectory(Path.GetDirectoryName(destination)!);
        using var input = new FileStream(source, FileMode.Open, FileAccess.Read, FileShare.Read);
        using var output = new FileStream(destination, FileMode.CreateNew, FileAccess.Write, FileShare.None);
        input.CopyTo(output);
        output.Flush(flushToDisk: true);
    }

    private static bool IsPreference(string name)
    {
        foreach (string preference in PreferenceNames)
            if (preference.Equals(name, StringComparison.OrdinalIgnoreCase)) return true;
        return false;
    }

    public void CopyPreferences(string profile)
    {
        AssertProfile(profile);
        CopyPreference(Path.Combine(originalUserRoot, "Saved", "Config", "Windows", "GameUserSettings.ini"),
            Path.Combine(profile, "Saved", "Config", "Windows", "GameUserSettings.ini"));
        // Unlike ordinary save slots, these are rooted at the native save base, not the Steam account.
        foreach (string name in PreferenceNames)
            CopyPreference(Path.Combine(gameRoot, "ProjectPBZ", "Saved", name), Path.Combine(profile, "NativeSaveGames", name));
    }

    private static void CopyPreference(string source, string destination)
    {
        AssertNoReparsePoint(source);
        if (File.Exists(source)) CopyDurable(source, destination);
    }

    internal static JsonObject ReadObject(string path)
    {
        AssertNoReparsePoint(path);
        using var stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read);
        return JsonNode.Parse(stream) as JsonObject ?? throw new InvalidDataException($"Expected a JSON object: {path}");
    }

    internal static string? Text(JsonObject value, string name) =>
        value[name] is JsonValue scalar && scalar.TryGetValue<string>(out string? text) ? text : null;

    internal static bool NumberEquals(JsonNode? value, int expected) =>
        value is JsonValue scalar && scalar.TryGetValue<double>(out double number) && number == expected;

    internal static void WriteJsonDurable(string path, JsonObject value)
    {
        AssertNoReparsePoint(path);
        using var stream = new FileStream(path, FileMode.CreateNew, FileAccess.Write, FileShare.None);
        // JsonNode's built-in primitive converters need no reflection metadata in NativeAOT.
        using (var writer = new Utf8JsonWriter(stream)) value.WriteTo(writer);
        stream.Flush(flushToDisk: true);
    }

    private static void AssertCheckpointState(JsonObject state, string id)
    {
        string? slot = Text(state, "nativeSlot");
        int wave = NumberEquals(state["wave"], 1) ? 1 : NumberEquals(state["wave"], 2) ? 2 : NumberEquals(state["wave"], 3) ? 3 : 0;
        if (!NumberEquals(state["schema"], 1) || Text(state, "checkpoint") != id || wave == 0 || slot is null || !NativeSlotPattern.IsMatch(slot))
            throw new InvalidDataException("Invalid saved run boundary.");
        if (state["equipment"] is not JsonObject equipment || state["floor"] is null ||
            !JsonNode.DeepEquals(equipment["floor"], state["floor"]) || !NumberEquals(equipment["wave"], wave) ||
            equipment["sections"] is not JsonArray sections)
            throw new InvalidDataException("Equipment snapshot does not match the completed wave.");
        bool hasShop = equipment.TryGetPropertyValue("shop", out JsonNode? shop);
        bool matchingShop = !hasShop || (shop is JsonValue scalar && scalar.TryGetValue<bool>(out bool open) && open == (wave != 1));
        if (wave == 1 && (sections.Count != 0 || !matchingShop))
            throw new InvalidDataException("Wave one cannot contain an active shop.");
        if (wave != 1 && (sections.Count == 0 || !matchingShop))
            throw new InvalidDataException("Bell checkpoint is missing its current shop.");
    }

    private static bool IsNativePath(string path)
    {
        return path.StartsWith("NativeSaveGames/", StringComparison.Ordinal) && NativePathPattern.IsMatch(path) &&
            !path.Contains("..", StringComparison.Ordinal) && !path.Contains("//", StringComparison.Ordinal) &&
            !path.Contains("/./", StringComparison.Ordinal) && !path.EndsWith("/.", StringComparison.Ordinal) && !path.EndsWith('/');
    }

    private static string Hash(string path)
    {
        AssertNoReparsePoint(path);
        using var stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read);
        return Convert.ToHexString(SHA256.HashData(stream));
    }

    private static JsonArray ManifestFiles(JsonObject manifest) => manifest["files"] as JsonArray ??
        throw new InvalidDataException("Invalid checkpoint completion manifest.");

    private static (string Path, string Hash) ManifestEntry(JsonNode? node)
    {
        if (node is not JsonObject entry || Text(entry, "path") is not string path ||
            (path != "state.json" && !IsNativePath(path)) || Text(entry, "sha256") is not string hash || !HashPattern.IsMatch(hash))
            throw new InvalidDataException("Unsafe checkpoint path or invalid file hash.");
        return (path, hash);
    }

    public Checkpoint ReadCheckpoint(string profile)
    {
        AssertProfile(profile);
        if (IsDead(profile)) throw new IOException("This run has ended and cannot be resumed.");
        JsonObject pointer = ReadObject(Path.Combine(profile, "checkpoint.json"));
        string? id = Text(pointer, "id");
        if (!NumberEquals(pointer["schema"], 1) || !IsJobId(id)) throw new InvalidDataException("Invalid checkpoint pointer.");
        string directory = Path.Combine(profile, "Checkpoints", id!);
        JsonObject manifest = ReadObject(Path.Combine(directory, "complete.json"));
        if (!NumberEquals(manifest["schema"], 1) || Text(manifest, "id") != id) throw new InvalidDataException("Incomplete checkpoint.");
        var paths = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        foreach (JsonNode? node in ManifestFiles(manifest))
        {
            var entry = ManifestEntry(node);
            if (!paths.Add(entry.Path)) throw new InvalidDataException($"Duplicate checkpoint path: {entry.Path}");
            if (!Hash(Path.Combine(directory, entry.Path)).Equals(entry.Hash, StringComparison.OrdinalIgnoreCase))
                throw new InvalidDataException($"Checkpoint data is damaged: {entry.Path}");
        }
        if (!paths.Contains("state.json")) throw new InvalidDataException("Custom run state is absent from completion manifest.");
        JsonObject state = ReadObject(Path.Combine(directory, "state.json"));
        AssertCheckpointState(state, id!);
        string? container = Text(manifest, "nativeContainer");
        if (container is null || !IsNativePath(container) || !ContainerPattern.IsMatch(container) || !paths.Contains(container))
            throw new InvalidDataException("Native save container is absent from completion manifest.");
        if (IsDead(profile)) throw new IOException("This run has ended and cannot be resumed.");
        return new Checkpoint(directory, state, manifest);
    }

    public void RestoreCheckpoint(string profile)
    {
        // The launcher holds the lock and has waited for every old game writer to exit.
        Checkpoint saved = ReadCheckpoint(profile);
        string native = Path.Combine(profile, "NativeSaveGames");
        string restored = native + ".restore-" + Guid.NewGuid().ToString("N");
        string previous = native + ".previous-" + Guid.NewGuid().ToString("N");
        bool restoredOwned = false;
        bool previousMoved = false;
        bool installed = false;
        try
        {
            AssertNoReparsePoint(native);
            AssertAbsent(restored);
            AssertAbsent(previous);
            Directory.CreateDirectory(restored);
            restoredOwned = true;
            foreach (JsonNode? node in ManifestFiles(saved.Manifest))
            {
                var entry = ManifestEntry(node);
                if (entry.Path == "state.json") continue;
                string destination = Path.Combine(restored, entry.Path[16..]);
                CopyDurable(Path.Combine(saved.Directory, entry.Path), destination);
                if (!Hash(destination).Equals(entry.Hash, StringComparison.OrdinalIgnoreCase))
                    throw new InvalidDataException($"Checkpoint data changed during restore: {entry.Path}");
            }
            // The checkpoint rolls back progress, not changes to the live profile's settings.
            // Older manifests can still supply a preference that is missing from the live profile.
            foreach (string name in PreferenceNames)
            {
                string source = Path.Combine(native, name);
                AssertNoReparsePoint(source);
                if (!File.Exists(source)) continue;
                string destination = Path.Combine(restored, name);
                AssertNoReparsePoint(destination);
                File.Delete(destination);
                CopyDurable(source, destination);
            }
            if (IsDead(profile)) throw new IOException("This run has ended and cannot be resumed.");
            AssertNoReparsePoint(native);
            if (Directory.Exists(native))
            {
                Directory.Move(native, previous);
                previousMoved = true;
            }
            Directory.Move(restored, native);
            restoredOwned = false;
            installed = true;
            if (IsDead(profile)) throw new IOException("This run ended during checkpoint restore.");
            // Keep the previous namespace, as the legacy launcher does; death cleanup owns it.
        }
        catch (Exception error)
        {
            try
            {
                if (IsDead(profile)) RemoveDeadPayload(profile);
                else
                {
                    if (previousMoved && !installed)
                    {
                        AssertNoReparsePoint(native);
                        AssertNoReparsePoint(previous);
                        Directory.Move(previous, native);
                    }
                    if (restoredOwned) RemovePath(restored);
                    if (IsDead(profile)) RemoveDeadPayload(profile);
                }
            }
            catch (Exception rollbackError)
            {
                throw new IOException("Checkpoint restore rollback failed.", new AggregateException(error, rollbackError));
            }
            throw;
        }
    }

    private static void AssertAbsent(string path)
    {
        AssertNoReparsePoint(path);
        if (File.Exists(path) || Directory.Exists(path)) throw new IOException($"Checkpoint generation already exists: {path}");
    }

    public void Execute(string profile, string operation, string? checkpointId, string jobId)
    {
        profile = Normalize(profile);
        operation = operation.Equals("Checkpoint", StringComparison.OrdinalIgnoreCase) ? "Checkpoint" :
            operation.Equals("Discard", StringComparison.OrdinalIgnoreCase) ? "Discard" :
            throw new ArgumentException("Storage operations must be Checkpoint or Discard.", nameof(operation));
        if (!IsJobId(jobId)) throw new ArgumentException("Operations require a JobId formatted as digits-digits.", nameof(jobId));
        AssertProfile(profile);
        if (!Directory.Exists(profile)) throw new IOException("Worker operations require an existing isolated profile directory.");
        var receipt = new OperationReceipt(this, profile, operation, checkpointId, jobId);
        FileStream? handle = null;
        try
        {
            handle = Lock(profile);
            if (File.Exists(receipt.ResultPath)) throw new IOException("This JobId already has a receipt; every operation requires a unique JobId.");
            if (operation == "Checkpoint")
            {
                if (!IsJobId(checkpointId)) throw new ArgumentException("Invalid checkpoint identifier.", nameof(checkpointId));
                CaptureCheckpoint(receipt, checkpointId!);
            }
            else
            {
                if (checkpointId is not null) throw new ArgumentException("CheckpointId is only valid for Checkpoint.", nameof(checkpointId));
                RemoveDeadPayload(profile);
                receipt.Publish(success: true, error: null);
            }
        }
        catch (Exception error)
        {
            try { receipt.PublishFailureIfAbsent(error.Message); }
            catch (Exception receiptError) { Console.Error.WriteLine($"Could not publish operation failure receipt: {receiptError.Message}"); }
            throw;
        }
        finally { handle?.Dispose(); }
    }

    internal void WriteFailureReceipt(string profile, string operation, string? checkpointId, string jobId, string message)
    {
        AssertProfile(profile);
        if (!IsJobId(jobId)) throw new ArgumentException("Invalid operation identifier.", nameof(jobId));
        new OperationReceipt(this, profile, operation, checkpointId, jobId).PublishFailureIfAbsent(message);
    }

    private sealed class OperationReceipt
    {
        private readonly ProfileStore store;
        private readonly string operation;
        private readonly string? checkpointId;
        private readonly string jobId;
        private readonly string temporaryPath;
        private readonly string cancelPath;
        private bool written;
        public string Profile { get; }
        public string ResultPath { get; }

        public OperationReceipt(ProfileStore store, string profile, string operation, string? checkpointId, string jobId)
        {
            this.store = store;
            Profile = profile;
            this.operation = operation;
            this.checkpointId = checkpointId;
            this.jobId = jobId;
            ResultPath = Path.Combine(profile, "operation-" + jobId + ".json");
            temporaryPath = ResultPath + ".tmp-" + Guid.NewGuid().ToString("N");
            cancelPath = Path.Combine(profile, "operation-" + jobId + ".cancel");
            AssertNoReparsePoint(ResultPath);
            AssertNoReparsePoint(temporaryPath);
            AssertNoReparsePoint(cancelPath);
            if (Directory.Exists(ResultPath)) throw new IOException("The operation receipt must be a file.");
        }

        public void AssertActive()
        {
            if (store.IsDead(Profile)) throw new IOException("Cannot save an ended run.");
            AssertNoReparsePoint(cancelPath);
            if (Directory.Exists(cancelPath)) throw new IOException("The operation cancellation marker must be a file.");
            if (File.Exists(cancelPath)) throw new OperationCanceledException("Checkpoint operation was cancelled.");
        }

        public void PublishFailureIfAbsent(string message)
        {
            AssertNoReparsePoint(ResultPath);
            if (written || File.Exists(ResultPath)) return;
            try { Publish(success: false, error: message); }
            catch (IOException) when (File.Exists(ResultPath)) { AssertNoReparsePoint(ResultPath); }
        }

        public void Publish(bool success, string? error)
        {
            AssertNoReparsePoint(ResultPath);
            AssertNoReparsePoint(temporaryPath);
            var json = new JsonObject
            {
                ["schema"] = 1, ["id"] = jobId, ["operation"] = operation,
                ["checkpoint"] = operation == "Checkpoint" ? checkpointId : null,
                ["success"] = success, ["error"] = success ? null : error
            };
            try
            {
                WriteJsonDurable(temporaryPath, json);
                if (success && operation == "Checkpoint") AssertActive();
                // Publication is terminal: no payload changes may follow a success receipt.
                // Move without overwrite makes every terminal receipt immutable.
                File.Move(temporaryPath, ResultPath);
                written = true;
            }
            catch
            {
                RemovePath(temporaryPath);
                throw;
            }
        }
    }

    private void CaptureCheckpoint(OperationReceipt receipt, string id)
    {
        string profile = receipt.Profile;
        string statePath = Path.Combine(profile, "pending-" + id + ".json");
        string source = Path.Combine(profile, "NativeSaveGames");
        string checkpointRoot = Path.Combine(profile, "Checkpoints");
        string staging = Path.Combine(checkpointRoot, id + ".pending");
        string complete = Path.Combine(checkpointRoot, id);
        string pointer = Path.Combine(profile, "checkpoint.json");
        string temporary = pointer + "." + id;
        bool stagingOwned = false, completeOwned = false, temporaryOwned = false, published = false;
        byte[]? previousPointer = null;
        try
        {
            receipt.AssertActive();
            AssertNoReparsePoint(statePath);
            byte[] stateBytes = File.ReadAllBytes(statePath);
            ReadOnlySpan<byte> stateJson = stateBytes;
            if (stateJson.StartsWith("\uFEFF"u8)) stateJson = stateJson[3..];
            JsonObject state = JsonNode.Parse(stateJson) as JsonObject ?? throw new InvalidDataException("Invalid pending checkpoint state.");
            AssertCheckpointState(state, id);
            var nativeFiles = new List<string>();
            string? nativeContainer = null;
            foreach (string file in SafeFiles(source))
            {
                string name = Path.GetFileName(file);
                if (ProbePattern.IsMatch(name)) continue;
                nativeFiles.Add(file);
                if (!name.Equals("PBZSaveGame.sav", StringComparison.OrdinalIgnoreCase)) continue;
                if (nativeContainer is not null) throw new InvalidDataException("Expected one isolated native save container.");
                nativeContainer = "NativeSaveGames/" + Path.GetRelativePath(source, file).Replace('\\', '/');
            }
            if (nativeContainer is null || !IsNativePath(nativeContainer) || !ContainerPattern.IsMatch(nativeContainer))
                throw new InvalidDataException("Expected one isolated native save container in a native account directory.");
            AssertNoReparsePoint(checkpointRoot);
            Directory.CreateDirectory(checkpointRoot);
            AssertAbsent(staging);
            AssertAbsent(complete);
            AssertAbsent(temporary);
            AssertNoReparsePoint(pointer);
            if (Directory.Exists(pointer)) throw new IOException("The checkpoint pointer must be a file.");
            if (File.Exists(pointer)) previousPointer = File.ReadAllBytes(pointer);
            Directory.CreateDirectory(staging);
            stagingOwned = true;
            var files = new JsonArray();
            foreach (string file in nativeFiles)
            {
                receipt.AssertActive();
                string relative = "NativeSaveGames/" + Path.GetRelativePath(source, file).Replace('\\', '/');
                if (!IsNativePath(relative)) throw new InvalidDataException($"Unsafe checkpoint path: {relative}");
                string target = Path.Combine(staging, relative);
                CopyDurable(file, target);
                string hash = Hash(target);
                if (!Hash(file).Equals(hash, StringComparison.OrdinalIgnoreCase))
                    throw new IOException("Native save changed during completed-wave checkpoint capture.");
                files.Add((JsonNode)new JsonObject { ["path"] = relative, ["sha256"] = hash });
            }
            string targetState = Path.Combine(staging, "state.json");
            WriteDurable(targetState, stateBytes);
            files.Add((JsonNode)new JsonObject { ["path"] = "state.json", ["sha256"] = Convert.ToHexString(SHA256.HashData(stateBytes)) });
            foreach (JsonNode? node in files)
            {
                receipt.AssertActive();
                var entry = ManifestEntry(node);
                if (entry.Path == "state.json") continue;
                if (!Hash(Path.Combine(source, entry.Path[16..])).Equals(entry.Hash, StringComparison.OrdinalIgnoreCase))
                    throw new IOException("Native files changed before checkpoint completion.");
            }
            var manifest = new JsonObject { ["schema"] = 1, ["id"] = id, ["nativeContainer"] = nativeContainer, ["files"] = files };
            WriteJsonDurable(Path.Combine(staging, "complete.json"), manifest);
            receipt.AssertActive();
            Directory.Move(staging, complete);
            completeOwned = true;
            stagingOwned = false;
            temporaryOwned = true;
            WriteJsonDurable(temporary, new JsonObject { ["schema"] = 1, ["id"] = id });
            receipt.AssertActive();
            AssertNoReparsePoint(pointer);
            if (previousPointer is not null) File.Replace(temporary, pointer, destinationBackupFileName: null);
            else File.Move(temporary, pointer);
            published = true;
            receipt.AssertActive();
            AssertNoReparsePoint(statePath);
            File.Delete(statePath);
            receipt.Publish(success: true, error: null);
        }
        catch (Exception error)
        {
            try
            {
                if (IsDead(profile)) RemoveDeadPayload(profile);
                else
                {
                    if (published)
                    {
                        AssertNoReparsePoint(pointer);
                        if (previousPointer is not null)
                        {
                            WriteDurable(temporary, previousPointer);
                            // A tombstone always wins, including one arriving during rollback.
                            if (!IsDead(profile))
                            {
                                if (File.Exists(pointer)) File.Replace(temporary, pointer, destinationBackupFileName: null);
                                else File.Move(temporary, pointer);
                            }
                        }
                        else File.Delete(pointer);
                    }
                    // Never remove a generation that this attempt did not create.
                    if (stagingOwned) RemovePath(staging);
                    if (completeOwned) RemovePath(complete);
                    if (temporaryOwned) RemovePath(temporary);
                    if (IsDead(profile)) RemoveDeadPayload(profile);
                }
            }
            catch (Exception rollbackError)
            {
                throw new IOException("Checkpoint rollback failed.", new AggregateException(error, rollbackError));
            }
            throw;
        }
    }
}
