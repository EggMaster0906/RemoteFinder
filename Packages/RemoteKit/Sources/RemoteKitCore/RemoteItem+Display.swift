extension RemoteItem {
    /// `ls -l` 形式的權限字串，例如 `drwxr-xr-x`。沒有權限資訊時為 nil。
    /// Windows 主機的權限為合成值，UI 不顯示（F3）。
    public var permissionString: String? {
        guard let mode = permissions else { return nil }
        let type: Character = switch kind {
        case .directory: "d"
        case .symlink: "l"
        case .file: "-"
        case .other: "?"
        }
        var result = String(type)
        let bits: [(UInt32, Character)] = [
            (0o400, "r"), (0o200, "w"), (0o100, "x"),
            (0o040, "r"), (0o020, "w"), (0o010, "x"),
            (0o004, "r"), (0o002, "w"), (0o001, "x"),
        ]
        for (bit, char) in bits { result.append(mode & bit != 0 ? char : "-") }
        // setuid / setgid / sticky
        func replace(_ index: Int, set: Bool, exec: Character, noExec: Character) {
            guard set else { return }
            let i = result.index(result.startIndex, offsetBy: index)
            result.replaceSubrange(i...i, with: String(result[i] == "x" ? exec : noExec))
        }
        replace(3, set: mode & 0o4000 != 0, exec: "s", noExec: "S")
        replace(6, set: mode & 0o2000 != 0, exec: "s", noExec: "S")
        replace(9, set: mode & 0o1000 != 0, exec: "t", noExec: "T")
        return result
    }
}
