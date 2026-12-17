import Foundation
import SwiftUI

// MARK: - Folder Node
struct FolderNode: Identifiable, Hashable {
    let id: UUID
    let name: String
    let path: String
    let isExpanded: Bool
    let children: [FolderNode]
    let tracks: [Track]
    let level: Int
    
    init(id: UUID = UUID(), name: String, path: String, isExpanded: Bool = false, children: [FolderNode] = [], tracks: [Track] = [], level: Int = 0) {
        self.id = id
        self.name = name
        self.path = path
        self.isExpanded = isExpanded
        self.children = children
        self.tracks = tracks
        self.level = level
    }

    func replacingTrack(_ track: Track) -> FolderNode {
        FolderNode(
            id: id,
            name: name,
            path: path,
            isExpanded: isExpanded,
            children: children.map { $0.replacingTrack(track) },
            tracks: tracks.map { $0.id == track.id ? track : $0 },
            level: level
        )
    }
    
    var hasChildren: Bool {
        return !children.isEmpty || !tracks.isEmpty
    }
    
    var allTracks: [Track] {
        var allTracks = tracks
        for child in children {
            allTracks.append(contentsOf: child.allTracks)
        }
        return allTracks
    }
    
    var displayName: String {
        if name.isEmpty {
            return "Root"
        }
        return name
    }
    
    // MARK: - Hashable
    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
    
    static func == (lhs: FolderNode, rhs: FolderNode) -> Bool {
        return lhs.id == rhs.id
    }
}

// MARK: - Folder Hierarchy Builder
class FolderHierarchyBuilder {
    static func buildHierarchy(from tracks: [Track], rootPath: String? = nil) -> [FolderNode] {
        let rootPath = normalizedRootPath(rootPath)
        var folderMap: [String: [Track]] = [:]

        // Group tracks by their (standardised) folder path
        for track in tracks {
            let folderPath = URL(fileURLWithPath: track.path).deletingLastPathComponent().standardizedFileURL.path
            folderMap[folderPath, default: []].append(track)
        }

        // Build nested folder structure
        // Start with folders that directly contain tracks, then add ancestor folders up to a boundary:
        // - inside the collection root: the root (or the volume root, if that is deeper);
        // - otherwise (no root, or a track outside it): the deepest common ancestor of those
        //   folders on the same volume, so each volume gets its own top-level node(s).
        // `/` itself is never a node: walking up from `/` gives `/..`, `/../..`, … forever.
        let trackFolderPaths = Set(folderMap.keys)
        var allFolderPaths = trackFolderPaths

        let unrootedFolders = trackFolderPaths.filter { folder in
            rootPath.map { !isPath(folder, inside: $0) } ?? true
        }
        let commonAncestorByVolume = Dictionary(grouping: unrootedFolders, by: volumeRoot(of:))
            .mapValues(commonAncestor(of:))

        // Ensure ancestor folders (that might not directly contain tracks) are included in the tree
        for folderPath in trackFolderPaths {
            let volume = volumeRoot(of: folderPath)
            let boundary: String
            if let rootPath, isPath(folderPath, inside: rootPath) {
                boundary = isPath(volume, inside: rootPath) ? volume : rootPath
            } else {
                boundary = commonAncestorByVolume[volume] ?? volume
            }

            var currentPath = folderPath
            while currentPath != boundary {
                let parentPath = (currentPath as NSString).deletingLastPathComponent
                // Stop below the filesystem root, and whenever no progress is made
                if parentPath == "/" || parentPath.isEmpty || parentPath == currentPath {
                    break
                }
                allFolderPaths.insert(parentPath)
                currentPath = parentPath
            }
        }
        var folderNodes: [String: FolderNode] = [:]

        // If no root path specified, levels are relative to the common root among all paths
        let commonPrefix = rootPath == nil
            ? findCommonPrefix(allFolderPaths.map { $0.components(separatedBy: "/").filter { !$0.isEmpty } })
            : nil

        // Create all folder nodes first
        for folderPath in allFolderPaths {
            let pathComponents = folderPath.components(separatedBy: "/").filter { !$0.isEmpty }
            let folderName = pathComponents.last ?? "Unknown"

            // Calculate level relative to root path
            let level: Int
            if let rootPath = rootPath {
                let rootComponents = rootPath.components(separatedBy: "/").filter { !$0.isEmpty }
                let relativeLevel = pathComponents.count - rootComponents.count
                level = max(0, relativeLevel - 1) // Ensure level is never negative
            } else {
                if let commonPrefix {
                    let relativeLevel = pathComponents.count - commonPrefix.count
                    level = max(0, relativeLevel - 1)
                } else {
                    level = pathComponents.count - 1 // Fallback to original behavior
                }
            }
            
            let folderNode = FolderNode(
                name: folderName,
                path: folderPath,
                isExpanded: false,
                children: [],
                tracks: folderMap[folderPath] ?? [],
                level: level
            )
            
            folderNodes[folderPath] = folderNode
        }
        
        // Build parent-child relationships using paths only, then assemble a deep tree.
        // Storing [FolderNode] snapshots and updating parents in arbitrary order left nested
        // folders with empty `children` (stale value types), so folder-only parents had no chevron.
        var rootFolderPaths: [String] = []
        var childrenMap: [String: [String]] = [:]
        
        for folderPath in allFolderPaths {
            let pathURL = URL(fileURLWithPath: folderPath)
            let parentPath = pathURL.deletingLastPathComponent().path
            
            // If parent exists in our folder map, this is a child folder
            if allFolderPaths.contains(parentPath) && parentPath != folderPath {
                if childrenMap[parentPath] == nil {
                    childrenMap[parentPath] = []
                }
                childrenMap[parentPath]?.append(folderPath)
            } else {
                rootFolderPaths.append(folderPath)
            }
        }
        
        let rootFolders = rootFolderPaths.map {
            buildFolderNode(at: $0, folderNodes: folderNodes, childrenMap: childrenMap)
        }
        
        return sortFolderHierarchy(rootFolders)
    }
    
    /// Recursively builds folder nodes so each level references up-to-date nested `children`.
    private static func buildFolderNode(
        at path: String,
        folderNodes: [String: FolderNode],
        childrenMap: [String: [String]]
    ) -> FolderNode {
        guard let base = folderNodes[path] else {
            fatalError("Missing folder node for path: \(path)")
        }
        let childPaths = childrenMap[path] ?? []
        let builtChildren = childPaths.map {
            buildFolderNode(at: $0, folderNodes: folderNodes, childrenMap: childrenMap)
        }
        return FolderNode(
            name: base.name,
            path: base.path,
            isExpanded: base.isExpanded,
            children: builtChildren,
            tracks: base.tracks,
            level: base.level
        )
    }
    
    // MARK: - Path helpers

    /// nil for a missing, blank or `/` root (all mean "no root"); otherwise the standardised path
    /// without a trailing slash.
    private static func normalizedRootPath(_ rootPath: String?) -> String? {
        guard let trimmed = rootPath?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        let standardized = URL(fileURLWithPath: trimmed).standardizedFileURL.path
        return standardized == "/" || standardized.isEmpty ? nil : standardized
    }

    /// True if `path` is `ancestor` or below it, compared by whole path components.
    private static func isPath(_ path: String, inside ancestor: String) -> Bool {
        path == ancestor || path.hasPrefix(ancestor.hasSuffix("/") ? ancestor : ancestor + "/")
    }

    /// `/Volumes/<name>` for paths on a mounted volume, `/` otherwise.
    private static func volumeRoot(of path: String) -> String {
        let components = path.components(separatedBy: "/").filter { !$0.isEmpty }
        if components.count >= 2 && components[0] == "Volumes" {
            return "/Volumes/" + components[1]
        }
        return "/"
    }

    /// Deepest folder containing all `paths` (`/` if they share nothing).
    private static func commonAncestor(of paths: [String]) -> String {
        let components = paths.map { $0.components(separatedBy: "/").filter { !$0.isEmpty } }
        guard let prefix = findCommonPrefix(components) else { return "/" }
        return "/" + prefix.joined(separator: "/")
    }

    // Helper function to find the common prefix among path components
    private static func findCommonPrefix(_ pathComponents: [[String]]) -> [String]? {
        guard !pathComponents.isEmpty else { return nil }
        
        let firstPath = pathComponents[0]
        var commonPrefix: [String] = []
        
        for (index, component) in firstPath.enumerated() {
            // Check if all paths have the same component at this index
            let allMatch = pathComponents.allSatisfy { path in
                index < path.count && path[index] == component
            }
            
            if allMatch {
                commonPrefix.append(component)
            } else {
                break
            }
        }
        
        return commonPrefix.isEmpty ? nil : commonPrefix
    }
    

    
    private static func sortFolderHierarchy(_ folders: [FolderNode]) -> [FolderNode] {
        return folders.sorted { folder1, folder2 in
            // Sort folders first, then tracks
            if folder1.hasChildren && !folder2.hasChildren {
                return true
            } else if !folder1.hasChildren && folder2.hasChildren {
                return false
            } else {
                // Both are folders or both are leaf nodes, sort by name
                return folder1.name.localizedCaseInsensitiveCompare(folder2.name) == .orderedAscending
            }
        }.map { folder in
            // Recursively sort children
            let sortedChildren = sortFolderHierarchy(folder.children)
            let sortedTracks = folder.tracks.sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
            
            return FolderNode(
                name: folder.name,
                path: folder.path,
                isExpanded: folder.isExpanded,
                children: sortedChildren,
                tracks: sortedTracks,
                level: folder.level
            )
        }
    }
    

}

// MARK: - Folder Hierarchy Manager
class FolderHierarchyManager: ObservableObject {
    @Published var rootFolders: [FolderNode] = []
    @Published var expandedFolders: Set<String> = []
    @Published var selectedFolders: Set<String> = []
    
    func buildHierarchy(from tracks: [Track], rootPath: String? = nil) {
        rootFolders = FolderHierarchyBuilder.buildHierarchy(from: tracks, rootPath: rootPath)
    }

    func patchTrack(_ track: Track) {
        rootFolders = rootFolders.map { $0.replacingTrack(track) }
    }
    
    func toggleExpansion(for folderPath: String) {
        if expandedFolders.contains(folderPath) {
            expandedFolders.remove(folderPath)
        } else {
            expandedFolders.insert(folderPath)
        }
    }
    
    func isExpanded(_ folderPath: String) -> Bool {
        return expandedFolders.contains(folderPath)
    }
    
    func toggleSelection(for folderPath: String) {
        if selectedFolders.contains(folderPath) {
            selectedFolders.remove(folderPath)
        } else {
            selectedFolders.insert(folderPath)
        }
    }
    
    func isSelected(_ folderPath: String) -> Bool {
        return selectedFolders.contains(folderPath)
    }
    
    func getAllSelectedTracks() -> [Track] {
        var selectedTracks: [Track] = []
        
        func collectTracks(from folders: [FolderNode]) {
            for folder in folders {
                if selectedFolders.contains(folder.path) {
                    selectedTracks.append(contentsOf: folder.allTracks)
                }
                collectTracks(from: folder.children)
            }
        }
        
        collectTracks(from: rootFolders)
        return selectedTracks
    }
}
