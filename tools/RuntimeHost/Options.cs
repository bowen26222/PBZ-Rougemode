using System.Globalization;

namespace PBZRogue.Runtime;

internal sealed class Options
{
    public string GameRoot { get; init; } = AppContext.BaseDirectory;
    public string? ProfileDirectory { get; init; }
    public bool WaitForGameExit { get; init; }
    public string? ReadyFile { get; init; }
    public string Operation { get; init; } = "Launch";
    public bool Resume { get; init; }
    public string? CheckpointId { get; init; }
    public string? JobId { get; init; }
    public string Language { get; init; } = "en";
    public int GameProcessId { get; init; }
    public string? WorkerId { get; init; }

    public static Options Parse(string[] args)
    {
        var values = new Dictionary<string, string?>(StringComparer.OrdinalIgnoreCase);
        for (var index = 0; index < args.Length; index++)
        {
            var flag = args[index];
            if (!flag.StartsWith('-') || flag.Length == 1)
                throw new ArgumentException($"Expected a named option, got: {flag}");
            var name = flag[1..];
            var isSwitch = name.Equals("WaitForGameExit", StringComparison.OrdinalIgnoreCase)
                || name.Equals("Resume", StringComparison.OrdinalIgnoreCase);
            if (!isSwitch && !IsValueOption(name))
                throw new ArgumentException($"Unknown option: {flag}");
            if (values.ContainsKey(name)) throw new ArgumentException($"Duplicate option: {flag}");
            string? value = null;
            if (!isSwitch)
            {
                if (++index >= args.Length || string.IsNullOrWhiteSpace(args[index]) || args[index].StartsWith('-'))
                    throw new ArgumentException($"{flag} requires a value.");
                value = args[index];
            }
            values.Add(name, value);
        }

        string? Get(string key) => values.GetValueOrDefault(key);
        var language = Get("Language") ?? "en";
        if (!language.Equals("en", StringComparison.OrdinalIgnoreCase) && !language.Equals("zh", StringComparison.OrdinalIgnoreCase))
            throw new ArgumentException("Language must be en or zh.");
        var operation = Get("Operation") ?? "Launch";
        operation = operation.ToLowerInvariant() switch
        {
            "launch" => "Launch", "worker" => "Worker", "checkpoint" => "Checkpoint", "discard" => "Discard",
            _ => throw new ArgumentException("Operation must be Launch, Worker, Checkpoint, or Discard.")
        };
        var profile = Get("ProfileDirectory");
        var resume = values.ContainsKey("Resume");
        var launch = operation == "Launch";
        var worker = operation == "Worker";
        if ((!launch || resume) && profile is null)
            throw new ArgumentException("Resume, Worker, Checkpoint, and Discard require -ProfileDirectory.");
        if (!launch && (resume || values.ContainsKey("WaitForGameExit") || values.ContainsKey("ReadyFile")))
            throw new ArgumentException("Resume, WaitForGameExit, and ReadyFile are only valid for Launch.");
        if (operation != "Checkpoint" && values.ContainsKey("CheckpointId"))
            throw new ArgumentException("CheckpointId is only valid for Checkpoint.");
        if ((launch || worker) && values.ContainsKey("JobId"))
            throw new ArgumentException("JobId is only valid for Checkpoint or Discard.");
        if (!launch && !worker && !IsJobId(Get("JobId")))
            throw new ArgumentException("Checkpoint and Discard require a JobId formatted as digits-digits.");
        if (operation == "Checkpoint" && !IsJobId(Get("CheckpointId")))
            throw new ArgumentException("Checkpoint requires a CheckpointId formatted as digits-digits.");
        var processId = 0;
        if (worker)
        {
            if (!int.TryParse(Get("GameProcessId"), NumberStyles.None, CultureInfo.InvariantCulture, out processId) || processId <= 0)
                throw new ArgumentException("Worker requires a positive GameProcessId.");
            var workerId = Get("WorkerId");
            if (workerId is null || workerId.Length != 32 || !IsHex(workerId))
                throw new ArgumentException("Worker requires a 32-character hexadecimal WorkerId.");
        }
        else if (values.ContainsKey("GameProcessId") || values.ContainsKey("WorkerId"))
            throw new ArgumentException("GameProcessId and WorkerId are only valid for Worker.");
        var root = Path.TrimEndingDirectorySeparator(Path.GetFullPath(Get("GameRoot") ?? AppContext.BaseDirectory));
        if (!Directory.Exists(root)) throw new DirectoryNotFoundException($"Game directory not found: {root}");
        return new Options
        {
            GameRoot = root,
            ProfileDirectory = profile is null ? null : Path.TrimEndingDirectorySeparator(Path.GetFullPath(profile)),
            WaitForGameExit = values.ContainsKey("WaitForGameExit"),
            ReadyFile = Get("ReadyFile") is { } ready ? Path.GetFullPath(ready) : null,
            Operation = operation, Resume = resume, CheckpointId = Get("CheckpointId"), JobId = Get("JobId"),
            Language = language.ToLowerInvariant(), GameProcessId = processId, WorkerId = Get("WorkerId")
        };
    }

    private static bool IsValueOption(string name) => name.ToLowerInvariant() is
        "gameroot" or "profiledirectory" or "readyfile" or "operation" or "checkpointid" or "jobid"
        or "language" or "gameprocessid" or "workerid";

    private static bool IsJobId(string? value)
    {
        if (value is null) return false;
        var separator = value.IndexOf('-');
        if (separator <= 0 || separator == value.Length - 1) return false;
        for (var index = 0; index < value.Length; index++)
            if (index != separator && (value[index] < '0' || value[index] > '9')) return false;
        return true;
    }

    private static bool IsHex(string value)
    {
        foreach (var character in value)
            if (!((character >= '0' && character <= '9') || (character >= 'a' && character <= 'f') || (character >= 'A' && character <= 'F')))
                return false;
        return true;
    }
}
