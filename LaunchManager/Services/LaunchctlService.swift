import Foundation

struct LaunchctlService {
    var shell: ShellRunner
    var privilege: PrivilegeService

    init(shell: ShellRunner = DefaultShellRunner(),
         privilege: PrivilegeService = PrivilegeService()) {
        self.shell = shell
        self.privilege = privilege
    }

    // MARK: - List

    func listAll() throws -> [String: (pid: Int?, exitCode: Int?)] {
        let output = try shell.run("/bin/launchctl", arguments: ["list"])
        return parseListOutput(output)
    }

    func parseListOutput(_ output: String) -> [String: (pid: Int?, exitCode: Int?)] {
        var result: [String: (pid: Int?, exitCode: Int?)] = [:]
        let lines = output.components(separatedBy: "\n").dropFirst()
        for line in lines {
            let cols = line.components(separatedBy: "\t")
            guard cols.count == 3 else { continue }
            let pidStr  = cols[0].trimmingCharacters(in: .whitespaces)
            let codeStr = cols[1].trimmingCharacters(in: .whitespaces)
            let label   = cols[2].trimmingCharacters(in: .whitespaces)
            guard !label.isEmpty else { continue }
            result[label] = (pid: pidStr == "-" ? nil : Int(pidStr),
                             exitCode: Int(codeStr))
        }
        return result
    }

    // MARK: - Loaded service discovery

    /// Labels of every service currently loaded in a launchd domain (`launchctl print <domain>`).
    func serviceLabels(domain: String) throws -> [String] {
        let output = try shell.run("/bin/launchctl", arguments: ["print", domain])
        return Self.parseServiceLabels(output)
    }

    static func parseServiceLabels(_ output: String) -> [String] {
        var labels: [String] = []
        var inServices = false
        for line in output.components(separatedBy: "\n") {
            if !inServices {
                if line.trimmingCharacters(in: .whitespaces) == "services = {" { inServices = true }
                continue
            }
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("}") { break }
            // "<pid>\t<exit>\t<label>" for running services, "<tab>\t<label>" for idle ones.
            guard let label = line.components(separatedBy: "\t").last?
                    .trimmingCharacters(in: .whitespaces), !label.isEmpty else { continue }
            labels.append(label)
        }
        return labels
    }

    /// Plist path launchd recorded for each loaded service (`launchctl print <domain>/<label>`).
    /// One shell loop instead of one process per label; services without a plist path on disk
    /// (e.g. `application.*` login items submitted by runningboardd) are omitted.
    func plistPaths(domain: String, labels: [String]) -> [String: String] {
        guard !labels.isEmpty else { return [:] }
        let script = """
        tab=$(printf '\\t')
        for label in "$@"; do
            path=$(/bin/launchctl print '\(domain)'/"$label" 2>/dev/null \\
                | /usr/bin/awk -v t="$tab" 'index($0, t "path = ") == 1 { print substr($0, length(t "path = ") + 1) }')
            [ -n "$path" ] && printf '%s\\t%s\\n' "$label" "$path"
        done
        """
        guard let output = try? shell.run("/bin/sh", arguments: ["-c", script, "launchmanager"] + labels)
        else { return [:] }

        var result: [String: String] = [:]
        for line in output.components(separatedBy: "\n") {
            guard let tab = line.firstIndex(of: "\t") else { continue }
            let label = String(line[..<tab])
            let path = String(line[line.index(after: tab)...])
            if !label.isEmpty, !path.isEmpty { result[label] = path }
        }
        return result
    }

    // MARK: - Bootstrap / Bootout

    func bootstrap(_ url: URL, scope: LaunchItem.Scope) throws {
        let domain = launchdDomain(for: scope)
        if scope.requiresPrivilege {
            try privilege.run("/bin/launchctl bootstrap \(domain) \(shellQuote(url.path))")
        } else {
            _ = try shell.run("/bin/launchctl", arguments: ["bootstrap", domain, url.path])
        }
    }

    func bootout(_ url: URL, scope: LaunchItem.Scope) throws {
        let domain = launchdDomain(for: scope)
        if scope.requiresPrivilege {
            try privilege.run("/bin/launchctl bootout \(domain) \(shellQuote(url.path))")
        } else {
            _ = try shell.run("/bin/launchctl", arguments: ["bootout", domain, url.path])
        }
    }

    private func shellQuote(_ path: String) -> String {
        "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    // MARK: - Start / Stop (kickstart / kill)

    func start(_ label: String, scope: LaunchItem.Scope) throws {
        let target = "\(launchdDomain(for: scope))/\(label)"
        if scope.requiresPrivilege {
            try privilege.run("/bin/launchctl kickstart \(target)")
        } else {
            _ = try shell.run("/bin/launchctl", arguments: ["kickstart", target])
        }
    }

    func stop(_ label: String, scope: LaunchItem.Scope, signal: String = "SIGTERM") throws {
        let target = "\(launchdDomain(for: scope))/\(label)"
        // kill returns non-zero when process isn't running — treat as success
        if scope.requiresPrivilege {
            try? privilege.run("/bin/launchctl kill \(signal) \(target)")
        } else {
            _ = try? shell.run("/bin/launchctl", arguments: ["kill", signal, target])
        }
    }

    // MARK: - Override database

    func disabledLabels(domain: String) throws -> Set<String> {
        let output = try shell.run("/bin/launchctl", arguments: ["print-disabled", domain])
        return Self.parseDisabledLabels(output)
    }

    func enable(_ label: String, scope: LaunchItem.Scope) throws {
        let target = serviceTarget(label: label, scope: scope)
        if scope.requiresPrivilege {
            try privilege.run("/bin/launchctl enable \(shellQuote(target))")
        } else {
            _ = try shell.run("/bin/launchctl", arguments: ["enable", target])
        }
    }

    static func parseDisabledLabels(_ output: String) -> Set<String> {
        var labels = Set<String>()
        for line in output.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.contains("=>"), trimmed.contains("disabled") else { continue }
            guard let start = trimmed.firstIndex(of: "\""),
                  let end = trimmed[trimmed.index(after: start)...].firstIndex(of: "\"") else { continue }
            let label = String(trimmed[trimmed.index(after: start)..<end])
            if !label.isEmpty { labels.insert(label) }
        }
        return labels
    }

    // MARK: - Helpers

    private func serviceTarget(label: String, scope: LaunchItem.Scope) -> String {
        "\(launchdDomain(for: scope))/\(label)"
    }

    private func launchdDomain(for scope: LaunchItem.Scope) -> String {
        switch scope {
        case .systemDaemon:         return "system"
        case .userAgent, .systemAgent: return "gui/\(getuid())"
        }
    }
}
