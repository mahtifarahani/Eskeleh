import EskelehModels
import Foundation

/// Decides which of a project's targets a process that Eskeleh did not start belongs to.
enum TargetMatcher {
    /// `commands` are the argument lists of the server and its parents. nil when it can't tell for sure.
    static func match(_ targets: [RunTarget], commands: [[String]], directories: Set<String>, ports: Set<Int>) -> String? {
        // A shell keeps a whole command in one argument, so split on spaces too.
        let words = commands.map { args in
            Set(args.flatMap { $0.split(separator: " ") }.map { name(String($0)) })
        }
        let scored: [(id: String, score: Int)] = targets.compactMap { target in
            guard directories.contains(PathMatcher.normalize(target.workingDirectory)) else { return nil }
            // Whole words only: "dev" must not match a process running "dev:mock".
            let wanted = Set(target.command.split(separator: " ").map { name(String($0)) }).subtracting(["run"])
            guard wanted.count >= 2, words.contains(where: { wanted.isSubset(of: $0) }) else { return nil }
            return (target.id, target.defaultPort.map(ports.contains) == true ? 2 : 1)
        }
        guard let top = scored.map(\.score).max() else { return nil }
        let best = scored.filter { $0.score == top }
        return best.count == 1 ? best[0].id : nil
    }

    /// "/opt/pnpm/bin/pnpm.cjs" → "pnpm". Relative paths such as "./cmd/server" stay whole.
    private static func name(_ word: String) -> String {
        guard word.hasPrefix("/") else { return word.lowercased() }
        var last = (word as NSString).lastPathComponent.lowercased()
        for suffix in [".cjs", ".mjs", ".js"] where last.hasSuffix(suffix) { last.removeLast(suffix.count) }
        // npm and yarn run through "npm-cli.js" and "yarn.js".
        return last == "npm-cli" ? "npm" : last
    }
}
