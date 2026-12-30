// DialogueLines.swift
// Which of a subtitle's lines are dialogue, for matching only (every line still shows, re-timed).
// Songs, signs, credits and sound notes ("[door slams]", "♪ … ♪") differ from one release to the
// next and often have no counterpart in the video's own subtitle or in its speech, so comparing
// them only adds noise. When too few lines would be left, every line counts as before.
import Foundation

enum DialogueLines {
    /// With fewer dialogue lines than this the subtitle is matched whole.
    static let minimumLines = 30

    /// Style names that say a line isn't dialogue, as whole words ("Sign", "OP_Romaji", "ED-kara").
    private static let otherStyles: Set<String> = [
        "sign", "signs", "song", "songs", "lyric", "lyrics", "karaoke", "kara", "op", "ed", "opening", "ending",
        "insert", "romaji", "kanji", "title", "titles", "credit", "credits", "note", "notes", "eyecatch", "typeset", "ts", "logo",
    ]
    /// Override tags that place, animate or draw a line, or time its syllables.
    private static let typesetTags = ["\\pos", "\\move", "\\org", "\\clip", "\\iclip", "\\k", "\\K", "\\p1", "\\p2", "\\p4", "\\frx", "\\fry", "\\frz"]
    /// ♪ ♫ ♬ ♩ as characters, and as the bytes of UTF-8 read one character each.
    private static let notes = ["♪", "♫", "♬", "♩"].flatMap { note in
        [note, String(String.UnicodeScalarView(Array(note.utf8).map { Unicode.Scalar($0) }))]
    }

    /// Whether an SRT or WebVTT line's text is dialogue: at least one row of it isn't only a sound
    /// note or a song.
    static func isDialogue(text: String) -> Bool {
        let rows = text.split(whereSeparator: \.isNewline).map { plain(String($0)) }.filter { !$0.isEmpty }
        guard !rows.isEmpty else { return false }
        // A song or a note can run over two rows: look at the whole too.
        return !isNote(rows.joined(separator: " ")) && !rows.allSatisfy(isNote)
    }

    /// Whether an ASS event is dialogue, from what follows its times: style, speaker, three
    /// margins, effect and text.
    static func isDialogue(assFields rest: String) -> Bool {
        let fields = rest.split(separator: ",", maxSplits: 6, omittingEmptySubsequences: false).map(String.init)
        guard fields.count == 7 else { return true }
        let words = fields[0].lowercased().split { !$0.isLetter }.map(String.init)
        if words.contains(where: otherStyles.contains) { return false }
        if !fields[5].trimmingCharacters(in: .whitespaces).isEmpty { return false }
        if typesetTags.contains(where: fields[6].contains) { return false }
        return isDialogue(text: fields[6].replacingOccurrences(of: "\\N", with: "\n").replacingOccurrences(of: "\\n", with: "\n"))
    }

    /// The row without tags ("<i>", "{\an8}"), a leading dash and spaces.
    private static func plain(_ row: String) -> String {
        var out = ""
        var closing: Character?
        for character in row {
            if let end = closing {
                if character == end { closing = nil }
            } else if character == "<" {
                closing = ">"
            } else if character == "{" {
                closing = "}"
            } else {
                out.append(character)
            }
        }
        return out.trimmingCharacters(in: CharacterSet(charactersIn: "-–—").union(.whitespacesAndNewlines))
    }

    /// Only "[…]" or "(…)", or a song ("♪ …", "# … #").
    private static func isNote(_ row: String) -> Bool {
        if notes.contains(where: { row.hasPrefix($0) || row.hasSuffix($0) }) { return true }
        if row.count > 2, row.hasPrefix("#"), row.hasSuffix("#") { return true }
        for (open, close) in [("[", "]"), ("(", ")")] as [(Character, Character)] where row.first == open && row.last == close {
            // "(sighs) Well. (laughs)" has words outside its brackets.
            var depth = 0
            var outside = false
            for character in row {
                if character == open { depth += 1 } else if character == close { depth -= 1 }
                else if depth == 0, !character.isWhitespace { outside = true }
            }
            if !outside { return true }
        }
        return false
    }
}
