using System.ComponentModel;
using System.Diagnostics;
using System.Text;
using System.Text.Json;

namespace PBZRogue.Runtime;

internal sealed class Launcher
{
    private readonly Options options;
    private readonly ProfileStore store;
    private static readonly UTF8Encoding Utf8 = new(false);

    private Launcher(Options options)
    {
        this.options = options;
        store = new ProfileStore(options.GameRoot);
    }

    public static void Run(Options options)
    {
        try
        {
            new Launcher(options).Launch();
        }
        catch (Exception error)
        {
            // Publish even failures in profile-store construction, before readiness.
            try { WriteStatus(options, "error", error.Message); }
            catch (Exception statusError) { Console.Error.WriteLine($"Could not publish launch failure: {statusError.Message}"); }
            throw;
        }
    }

    private string Text(string chinese, string english) => options.Language == "zh" ? chinese : english;
    private Exception Failure(string chinese, string english) => new InvalidOperationException(Text(chinese, english));

    private static void WriteStatus(Options options, string state, string detail)
    {
        if (options.ReadyFile is null) return;
        ProfileStore.AssertNoReparsePoint(options.ReadyFile);
        File.WriteAllText(options.ReadyFile, state + "\n" + detail, Utf8);
    }

    private void NotCancelled()
    {
        if (options.ReadyFile is null) return;
        var path = options.ReadyFile + ".cancel";
        ProfileStore.AssertNoReparsePoint(path);
        if (Directory.Exists(path)) throw Failure("启动取消标记必须是文件。", "The launch cancellation marker must be a file.");
        if (File.Exists(path))
            throw Failure("上一个游戏进程已取消模式启动。", "Mode launch was cancelled by the previous game process.");
    }

    private void Launch()
    {
        var executable = Path.Combine(options.GameRoot, "platform", "steam", "PBZ.exe");
        if (!File.Exists(executable))
            throw Failure($"找不到游戏可执行文件：{executable}。请将完整模组包解压到游戏根目录。",
                $"Game executable not found: {executable}. Extract the complete mod package into the game root.");
        var version = FileVersionInfo.GetVersionInfo(executable).ProductVersion;
        if (!string.Equals(version, "CL-304629_JKS-17496", StringComparison.Ordinal))
            throw Failure($"尚未验证此游戏版本的存档目录覆盖功能：{version}",
                $"Save-directory overrides have not been verified for this game version: {version}");
        // Nexus Mods 5 ships its own DLL under the upstream UE4SS version label.
        var loader = Path.Combine(Path.GetDirectoryName(executable)!, "ue4ss", "UE4SS.dll");
        using (var library = File.OpenRead(loader))
            if (Convert.ToHexString(System.Security.Cryptography.SHA256.HashData(library))
                != "DC164B8EA0C48ADEC4829FF535E6E567216E8A75999CB8AB406820AC77F34CEA")
                throw Failure("请安装 Nexus Mods 5 的 UE4SS 1.0.4 完整主文件；未启动游戏。",
                    "Install the complete Nexus Mods 5 UE4SS 1.0.4 main file before launching.");
        if (Directory.EnumerateFiles(Path.Combine(options.GameRoot, "ProjectPBZ", "Content", "Paks"),
                "pakchunk999-PBZRogueSkills_P.*", SearchOption.AllDirectories).Any())
            throw Failure("检测到旧版无尽修炼脚本包，请先移除旧补丁。", "Remove the old Endless Trials script pak before launching.");
        // Steam's active client can differ from the depot manifest's LastOwner.
        // Put the read-only probe in the account namespace used by ordinary slots.
        var activeUser = Microsoft.Win32.Registry.GetValue(
            @"HKEY_CURRENT_USER\Software\Valve\Steam\ActiveProcess", "ActiveUser", null);
        if (activeUser is not int account || account == 0)
            throw Failure("请先登录 Steam，再启动独立存档。", "Sign in to Steam before starting an isolated run.");
        var steamId = (76561197960265728UL + unchecked((uint)account)).ToString(System.Globalization.CultureInfo.InvariantCulture);

        var running = FindRunningGames(executable);
        try
        {
            if (running.Count > 0 && !options.WaitForGameExit)
                throw Failure("请先关闭正在运行的游戏，或通过菜单切换时使用 -WaitForGameExit。",
                    "Close the running game first, or use -WaitForGameExit for a menu-initiated switch.");
            NotCancelled();
            var profiles = options.ProfileDirectory is null ? FindProfiles() : [];
            foreach (var candidate in profiles)
            {
                store.AssertProfile(candidate.FullName);
                store.ClearDeadProfile(candidate.FullName, NotCancelled);
            }
            var profile = options.ProfileDirectory;
            var resume = options.Resume;
            if (profile is null && profiles.Count > 0)
            {
                // The latest attempt is authoritative, including its tombstone or
                // absence of a checkpoint. Never fall back to an older surviving run.
                var latest = profiles[0].FullName;
                using var profileLock = store.Lock(latest, NotCancelled);
                var pointer = Path.Combine(latest, "checkpoint.json");
                ProfileStore.AssertNoReparsePoint(pointer);
                if (!store.IsDead(latest) && (File.Exists(pointer) || Directory.Exists(pointer)))
                {
                    profile = latest;
                    resume = true;
                }
            }
            profile ??= Path.Combine(store.RunsRoot, Guid.NewGuid().ToString("N"));
            store.AssertProfile(profile);
            Directory.CreateDirectory(profile);
            var nativeDirectory = Path.Combine(profile, "NativeSaveGames");
            using (store.Lock(profile, NotCancelled))
            {
                ProfileStore.AssertNoReparsePoint(nativeDirectory);
                if (resume) store.ReadCheckpoint(profile);
                else if (HasRunPayload(profile, nativeDirectory))
                    throw Failure("开始新一局需要空的独立存档；请使用 -Resume 继续检查点。",
                        "A new run requires an empty independent profile; use -Resume to continue a checkpoint.");
                Directory.CreateDirectory(nativeDirectory);
                // PBZ silently falls back to the story namespace if this directory
                // is unwritable. Fail before starting any native game process.
                var probe = Path.Combine(nativeDirectory, ".write-probe-" + Guid.NewGuid().ToString("N"));
                try { ProfileStore.WriteDurable(probe, [1]); }
                finally { File.Delete(probe); }
            }

            // Release the profile lock before readiness: the old game may need its
            // queue receiver to finish a save before it can quit normally.
            NotCancelled();
            WriteStatus(options, "ready", profile);
            foreach (var previous in running)
            {
                var elapsed = Stopwatch.StartNew();
                while (!previous.WaitForExit(500))
                {
                    NotCancelled();
                    if (elapsed.Elapsed >= TimeSpan.FromSeconds(60))
                        throw Failure("上一个游戏进程未退出，未启动独立实例。请正常关闭游戏后重试。",
                            "The previous game process did not exit. No isolated instance was launched. Close the game normally and retry.");
                }
            }
            NotCancelled();
            // A native process can recreate a dead container while closing.
            foreach (var candidate in profiles) store.ClearDeadProfile(candidate.FullName, NotCancelled);

            var workerId = Guid.NewGuid().ToString("N");
            Process game;
            using (store.Lock(profile, NotCancelled))
            {
                ProfileStore.AssertNoReparsePoint(nativeDirectory);
                if (resume) store.RestoreCheckpoint(profile);
                else
                {
                    if (HasRunPayload(profile, nativeDirectory))
                        throw Failure("等待上一个游戏退出期间，独立存档发生变化。",
                            "The independent profile changed while waiting for the previous game to exit.");
                    store.CopyPreferences(profile);
                }
                var namespaceProbe = "PBZRogueProbe_" + Guid.NewGuid().ToString("N");
                var accountDirectory = Path.Combine(nativeDirectory, "Steam", steamId);
                ProfileStore.AssertNoReparsePoint(accountDirectory);
                Directory.CreateDirectory(accountDirectory);
                ProfileStore.WriteDurable(Path.Combine(accountDirectory, namespaceProbe + ".sav"), [0]);
                var statePath = Path.Combine(profile, "run-state.json");
                ProfileStore.AssertNoReparsePoint(statePath);
                File.Delete(statePath);
                NotCancelled();
                var start = new ProcessStartInfo(executable)
                {
                    WorkingDirectory = Path.GetDirectoryName(executable)!
                };
                start.ArgumentList.Add("ProjectPBZ");
                start.ArgumentList.Add("-basedir=" + Path.Combine(options.GameRoot, "ProjectPBZ", "Binaries", "Win64"));
                start.ArgumentList.Add("-pc-platform=Steam");
                start.ArgumentList.Add("-UserDir=" + profile);
                start.ArgumentList.Add("-SaveGamesDir=" + nativeDirectory);
                start.ArgumentList.Add("-PBZRogue");
                start.ArgumentList.Add("-PBZRogueWorker=" + workerId);
                start.ArgumentList.Add("-PBZRogueProbe=" + namespaceProbe);
                start.ArgumentList.Add("-PBZRogueAccount=" + steamId);
                start.ArgumentList.Add("-PBZRogueLoader=nexus5-1.0.4");
                if (resume) start.ArgumentList.Add("-PBZRogueResume");
                // The game inherits Steam identity, but no launcher handles.
                // Restore the environment before creating the queue worker.
                var previousAppId = Environment.GetEnvironmentVariable("SteamAppId");
                var previousGameId = Environment.GetEnvironmentVariable("SteamGameId");
                try
                {
                    Environment.SetEnvironmentVariable("SteamAppId", "4115450");
                    Environment.SetEnvironmentVariable("SteamGameId", "4115450");
                    game = DetachedProcess.Start(start);
                }
                finally
                {
                    Environment.SetEnvironmentVariable("SteamAppId", previousAppId);
                    Environment.SetEnvironmentVariable("SteamGameId", previousGameId);
                }
            }
            using (game)
            {
                StartWorker(game, profile, workerId);
                WriteStatus(options, "started", profile);
                using (var output = new Utf8JsonWriter(Console.OpenStandardOutput()))
                {
                    output.WriteStartObject();
                    output.WriteNumber("ProcessId", game.Id);
                    output.WriteString("ProfileDirectory", profile);
                    output.WriteString("NativeSaveDirectory", nativeDirectory);
                    output.WriteEndObject();
                    output.Flush();
                }
                Console.WriteLine();
                if (options.ReadyFile is not null) WaitForModeEntry(game, profile);
            }
        }
        finally { foreach (var process in running) process.Dispose(); }
    }

    private List<DirectoryInfo> FindProfiles()
    {
        ProfileStore.AssertNoReparsePoint(store.RunsRoot);
        var profiles = new List<DirectoryInfo>();
        if (!Directory.Exists(store.RunsRoot)) return profiles;
        foreach (var candidate in new DirectoryInfo(store.RunsRoot).EnumerateDirectories())
            if (ProfileStore.IsProfileName(candidate.Name)) profiles.Add(candidate);
        profiles.Sort((left, right) =>
        {
            var comparison = right.CreationTimeUtc.CompareTo(left.CreationTimeUtc);
            return comparison != 0 ? comparison : StringComparer.OrdinalIgnoreCase.Compare(right.Name, left.Name);
        });
        return profiles;
    }

    private bool HasRunPayload(string profile, string nativeDirectory)
    {
        var pointer = Path.Combine(profile, "checkpoint.json");
        ProfileStore.AssertNoReparsePoint(pointer);
        return File.Exists(pointer) || Directory.Exists(pointer) || store.IsDead(profile)
            || (Directory.Exists(nativeDirectory) && Directory.EnumerateFileSystemEntries(nativeDirectory).Any());
    }

    private List<Process> FindRunningGames(string executable)
    {
        var matches = new List<Process>();
        var processes = Process.GetProcessesByName("PBZ");
        try
        {
            foreach (var process in processes)
            {
                try
                {
                    if (process.HasExited) continue;
                    var path = process.MainModule?.FileName;
                    if (path is null)
                        throw Failure("无法验证现有 PBZ 进程路径，请关闭游戏后重试。",
                            "Cannot verify the existing PBZ process path. Close the game and retry.");
                    if (string.Equals(path, executable, StringComparison.OrdinalIgnoreCase)) matches.Add(process);
                }
                catch (Win32Exception) when (process.HasExited) { }
                catch (InvalidOperationException) when (process.HasExited) { }
            }
            return matches;
        }
        catch
        {
            foreach (var process in matches) process.Dispose();
            throw;
        }
        finally
        {
            foreach (var process in processes)
                if (!matches.Contains(process)) process.Dispose();
        }
    }

    private void StartWorker(Process game, string profile, string workerId)
    {
        var executable = Environment.ProcessPath
            ?? throw Failure("无法确定独立启动器路径，请重新安装模组。", "Cannot locate the standalone launcher. Reinstall the mod.");
        var start = new ProcessStartInfo(executable)
        {
            WorkingDirectory = options.GameRoot
        };
        start.ArgumentList.Add("-Operation"); start.ArgumentList.Add("Worker");
        start.ArgumentList.Add("-GameRoot"); start.ArgumentList.Add(options.GameRoot);
        start.ArgumentList.Add("-ProfileDirectory"); start.ArgumentList.Add(profile);
        start.ArgumentList.Add("-GameProcessId"); start.ArgumentList.Add(game.Id.ToString(System.Globalization.CultureInfo.InvariantCulture));
        start.ArgumentList.Add("-WorkerId"); start.ArgumentList.Add(workerId);
        using var worker = DetachedProcess.Start(start);
        var ready = Path.Combine(profile, "save-worker-" + workerId + ".ready");
        var elapsed = Stopwatch.StartNew();
        while (true)
        {
            NotCancelled();
            ProfileStore.AssertNoReparsePoint(ready);
            if (File.Exists(ready))
            {
                using var record = JsonDocument.Parse(File.ReadAllText(ready));
                var root = record.RootElement;
                if (root.GetProperty("schema").GetInt32() != 1
                    || root.GetProperty("worker").GetString() != workerId
                    || root.GetProperty("process").GetInt32() != worker.Id)
                    throw Failure("隐藏存档后台就绪标记无效。", "Invalid hidden save worker readiness marker.");
                if (!worker.HasExited) return;
            }
            if (worker.HasExited)
            {
                var errorPath = Path.Combine(profile, "save-worker-" + workerId + ".error");
                ProfileStore.AssertNoReparsePoint(errorPath);
                var detail = File.Exists(errorPath) ? File.ReadAllText(errorPath) : $"Exit code {worker.ExitCode}";
                throw Failure("隐藏存档后台进程在就绪前退出：" + detail,
                    "Hidden save worker exited before readiness: " + detail);
            }
            if (game.HasExited)
                throw Failure("独立游戏在存档后台就绪前退出。请查看原生错误提示和 UE4SS.log。",
                    "The isolated game exited before its save worker became ready. Check the native error dialog and UE4SS.log.");
            if (elapsed.Elapsed >= TimeSpan.FromSeconds(10))
                throw Failure("等待隐藏存档后台进程就绪超时。请查看安全软件是否阻止启动器，然后重试。",
                    "Hidden save worker readiness timed out. Check whether security software blocked the launcher, then retry.");
            Thread.Sleep(50);
        }
    }

    private void WaitForModeEntry(Process game, string profile)
    {
        var statePath = Path.Combine(profile, "run-state.json");
        while (true)
        {
            NotCancelled();
            if (game.HasExited)
                throw Failure($"独立游戏在完成模式初始化前退出（退出码 {game.ExitCode}）。请查看原生错误提示和 UE4SS.log。存档目录：{profile}",
                    $"The isolated game exited before mode initialization finished (exit code {game.ExitCode}). Check the native error dialog and UE4SS.log. Save directory: {profile}");
            ProfileStore.AssertNoReparsePoint(statePath);
            JsonDocument? record = null;
            if (File.Exists(statePath))
            {
                // Lua rewrites this small record in place; a partial write is not a failure.
                try { record = JsonDocument.Parse(File.ReadAllText(statePath)); }
                catch (JsonException) { }
                catch (IOException) { }
            }
            using (record)
            {
                if (record is not null && record.RootElement.ValueKind == JsonValueKind.Object
                    && record.RootElement.TryGetProperty("phase", out var phase) && phase.ValueKind == JsonValueKind.String)
                {
                    if (phase.GetString() == "failed")
                    {
                        var reason = Text("详情见 UE4SS.log", "See UE4SS.log for details");
                        if (record.RootElement.TryGetProperty("error", out var detail) && detail.ValueKind == JsonValueKind.String)
                            reason = detail.GetString()!.Split('\n', 2)[0];
                        throw Failure($"爬塔初始化失败：{reason}\n独立存档目录：{profile}",
                            $"Endless Trials initialization failed: {reason}\nIsolated save directory: {profile}");
                    }
                    if (phase.GetString() is "ready" or "resume_ready" or "between" or "combat" or "rest" or "bell" or "shop" or "skills" or "ended")
                    {
                        WriteStatus(options, "entered", profile);
                        return;
                    }
                }
            }
            Thread.Sleep(250);
        }
    }
}
