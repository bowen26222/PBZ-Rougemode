using System.Diagnostics;
using System.Text.Json.Nodes;

namespace PBZRogue.Runtime;

internal static class SaveWorker
{
    public static void Run(Options options)
    {
        if (string.IsNullOrWhiteSpace(options.ProfileDirectory)) throw new ArgumentException("Save worker requires an isolated run profile.");
        string? workerId = options.WorkerId;
        if (workerId is null || workerId.Length != 32 || !workerId.All(char.IsAsciiHexDigit))
            throw new ArgumentException("Save worker requires a 32-digit hexadecimal WorkerId.");
        if (options.GameProcessId <= 0) throw new ArgumentException("Save worker requires a positive GameProcessId.");
        string profile = ProfileStore.Normalize(options.ProfileDirectory);
        var store = new ProfileStore(options.GameRoot);
        store.AssertProfile(profile);
        if (!Directory.Exists(profile)) throw new IOException("Save worker requires an existing isolated run profile.");
        string ready = Path.Combine(profile, "save-worker-" + workerId + ".ready");
        string temporary = ready + ".tmp-" + Guid.NewGuid().ToString("N");
        bool ownsReady = false;
        bool ownsTemporary = false;
        using Process game = Process.GetProcessById(options.GameProcessId);
        // Pin the process identity before publishing readiness, rather than following a reused PID.
        _ = game.Handle;
        try
        {
            ProfileStore.AssertNoReparsePoint(ready);
            ProfileStore.AssertNoReparsePoint(temporary);
            if (File.Exists(ready) || Directory.Exists(ready)) throw new IOException("This save worker already has a ready marker.");
            ownsTemporary = true;
            ProfileStore.WriteJsonDurable(temporary, new JsonObject
            {
                ["schema"] = 1, ["worker"] = workerId, ["process"] = Environment.ProcessId
            });
            File.Move(temporary, ready);
            ownsTemporary = false;
            ownsReady = true;
            bool gameExited = false;
            while (true)
            {
                // Snapshot each pass: operation execution may take time, and new requests
                // published meanwhile belong to the next pass rather than a live enumerator.
                ProfileStore.AssertNoReparsePoint(profile);
                int handled = 0;
                foreach (string request in Directory.GetFiles(profile, "operation-*.request.json", SearchOption.TopDirectoryOnly))
                {
                    string name = Path.GetFileName(request);
                    const string prefix = "operation-", suffix = ".request.json";
                    if (!name.StartsWith(prefix, StringComparison.OrdinalIgnoreCase) ||
                        !name.EndsWith(suffix, StringComparison.OrdinalIgnoreCase)) continue;
                    string id = name[prefix.Length..^suffix.Length];
                    if (!ProfileStore.IsJobId(id)) continue;
                    JsonObject job = ProfileStore.ReadObject(request);
                    // A profile can retain requests from a previous game instance. Never
                    // execute or remove another worker's requests, even after that game exits.
                    if (ProfileStore.Text(job, "worker") != workerId) continue;
                    string? operation = ProfileStore.Text(job, "operation");
                    if (!ProfileStore.NumberEquals(job["schema"], 1) || ProfileStore.Text(job, "id") != id ||
                        operation is not ("Checkpoint" or "Discard")) throw new InvalidDataException("Invalid save request.");
                    string? checkpoint = null;
                    if (operation == "Checkpoint")
                    {
                        checkpoint = ProfileStore.Text(job, "checkpoint");
                        if (!ProfileStore.IsJobId(checkpoint)) throw new InvalidDataException("Invalid checkpoint request.");
                    }
                    string result = Path.Combine(profile, "operation-" + id + ".json");
                    try
                    {
                        ProfileStore.AssertNoReparsePoint(result);
                        if (Directory.Exists(result)) throw new IOException("The operation receipt must be a file.");
                        if (!File.Exists(result)) store.Execute(profile, operation, checkpoint, id);
                        ProfileStore.AssertNoReparsePoint(result);
                        if (!File.Exists(result)) throw new IOException("Storage operation finished without a receipt.");
                    }
                    catch (Exception error)
                    {
                        store.WriteFailureReceipt(profile, operation, checkpoint, id, error.Message);
                    }
                    finally
                    {
                        // Lua waits for this deletion before consuming a terminal receipt.
                        ProfileStore.AssertNoReparsePoint(request);
                        File.Delete(request);
                    }
                    handled++;
                }
                if (gameExited)
                {
                    if (handled == 0) break;
                    continue;
                }
                game.Refresh();
                if (game.HasExited)
                {
                    // One final drain also catches requests published during the last
                    // long-running operation, before the game's exit was observed.
                    gameExited = true;
                    continue;
                }
                Thread.Sleep(50);
            }
        }
        finally
        {
            // A duplicate worker must never remove the real owner's ready marker.
            try
            {
                if (ownsReady)
                {
                    ProfileStore.AssertNoReparsePoint(ready);
                    File.Delete(ready);
                }
            }
            finally
            {
                if (ownsTemporary)
                {
                    ProfileStore.AssertNoReparsePoint(temporary);
                    File.Delete(temporary);
                }
            }
        }
    }
}
