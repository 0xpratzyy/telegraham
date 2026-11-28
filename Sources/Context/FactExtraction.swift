//
//  FactExtraction.swift
//  Pidgy — #48 context layer
//
//  The fold: given a chat's NEW messages + its currently-open loops, the model
//  returns new facts to add and which open loops the new messages just closed.
//  Runs through the existing `summarize(messages:prompt:)` provider escape hatch
//  (every provider implements it): instructions + open loops go in the system
//  prompt, the transcript is the rendered messages, and we parse the JSON reply.
//

import Foundation

// MARK: - Wire DTOs

struct FactDTO: Codable {
    let subject: String
    let predicate: String
    let object: String
    let action: String?
    let kind: String?          // i_owe loops only: "reply" vs "action"
    let sourceMsg: Int?        // the [N] of the transcript message this loop is about
    let confidence: Double?
    let evidence: String?

    enum CodingKeys: String, CodingKey { case subject, predicate, object, action, kind, sourceMsg, confidence, evidence }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        subject = (try? c.decode(String.self, forKey: .subject)) ?? ""
        predicate = (try? c.decode(String.self, forKey: .predicate)) ?? ""
        object = (try? c.decode(String.self, forKey: .object)) ?? ""
        action = try? c.decodeIfPresent(String.self, forKey: .action)
        kind = try? c.decodeIfPresent(String.self, forKey: .kind)
        if let i = try? c.decodeIfPresent(Int.self, forKey: .sourceMsg) {
            sourceMsg = i
        } else if let s = try? c.decodeIfPresent(String.self, forKey: .sourceMsg) {
            sourceMsg = Int(s.trimmingCharacters(in: CharacterSet(charactersIn: "[]# ")))
        } else {
            sourceMsg = nil
        }
        confidence = try? c.decodeIfPresent(Double.self, forKey: .confidence)
        evidence = try? c.decodeIfPresent(String.self, forKey: .evidence)
    }
}

/// A follow-up ping on an open loop ("any update?", "wen free tonight?") —
/// the loop's OPEN LOOPS number + the transcript [N] of the chasing message.
struct ChasedLoopDTO: Codable {
    let loop: Int?
    let sourceMsg: Int?

    enum CodingKeys: String, CodingKey { case loop, sourceMsg }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func lenientInt(_ key: CodingKeys) -> Int? {
            if let i = try? c.decodeIfPresent(Int.self, forKey: key) { return i }
            if let s = try? c.decodeIfPresent(String.self, forKey: key) {
                return Int(s.trimmingCharacters(in: CharacterSet(charactersIn: "[]# ")))
            }
            return nil
        }
        loop = lenientInt(.loop)
        sourceMsg = lenientInt(.sourceMsg)
    }
}

struct FactExtractionDTO: Codable {
    let facts: [FactDTO]?
    let resolvedLoops: [Int]?
    let chasedLoops: [ChasedLoopDTO]?

    enum CodingKeys: String, CodingKey { case facts, resolvedLoops, chasedLoops }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        facts = try? c.decodeIfPresent([FactDTO].self, forKey: .facts)
        if let ints = try? c.decodeIfPresent([Int].self, forKey: .resolvedLoops) {
            resolvedLoops = ints
        } else if let strs = try? c.decodeIfPresent([String].self, forKey: .resolvedLoops) {
            resolvedLoops = strs.compactMap(Int.init)
        } else {
            resolvedLoops = nil
        }
        chasedLoops = try? c.decodeIfPresent([ChasedLoopDTO].self, forKey: .chasedLoops)
    }
}

/// A resolved chase: re-anchor this open loop onto its latest follow-up ping —
/// rank date, evidence text, and deep link all move to the chase message.
struct ChasedLoopUpdate: Equatable, Sendable {
    var fingerprint: String
    var sourceMessageId: Int64
    var sourceText: String
    var date: Date
}

/// What the coordinator applies to the store: new facts + loops to close +
/// loops to bump onto their latest chase.
struct FactExtractionResult: Sendable {
    var drafts: [FactDraft]
    var resolvedFingerprints: [String]
    var chasedLoops: [ChasedLoopUpdate] = []
}

/// Narrow deterministic safety net for email obligations the model occasionally
/// drops despite explicit task language. This intentionally does not attempt
/// broad semantic classification: it only accepts strong action markers and
/// keeps verification codes and similar transactional noise out.
enum GmailActionFallback {
    static func drafts(messages: [TGMessage], chat: TGChat) -> [FactDraft] {
        messages.compactMap { message in
            guard !message.isOutgoing,
                  let rawText = message.textContent?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawText.isEmpty,
                  !GmailEligibilityPolicy.isHardNoise(
                    subject: chat.title,
                    sender: message.senderName,
                    body: rawText
                  ),
                  isExplicitAction(rawText) else { return nil }

            let subjectLine = rawText
                .split(whereSeparator: \Character.isNewline)
                .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty } ?? chat.title
            let action = actionTitle(in: rawText, fallbackSubject: subjectLine)
            let sender = cleanSender(message.senderName ?? chat.title)

            return FactDraft(
                subjectEntity: sender,
                predicate: .iOwe,
                objectText: action,
                action: action,
                loopKind: .action,
                objectEntity: nil,
                confidence: 0.94,
                validFrom: message.date,
                sourceChatId: chat.id,
                sourceChatTitle: chat.title,
                sourceMessageId: message.id,
                sourceText: rawText,
                senderName: sender
            )
        }
    }

    private static func isExplicitAction(_ text: String) -> Bool {
        let lower = text.lowercased()
        let hardNoise = [
            "verification code", "one-time password", "one time password",
            "your otp", "login code", "authentication code"
        ]
        guard !hardNoise.contains(where: lower.contains) else { return false }

        let strongPatterns = [
            #"\baction\s+required\b"#,
            #"\b(your\s+action\s+is|required\s+action\s+is)\s+required\b"#,
            #"\b(?:identity\s+|id\s+)?document\s+has\s+expired\b"#,
            #"\bplease\s+(complete|submit|sign|review|approve|pay|provide|upload|fill\s+out)\b[^\n]{0,180}\b(within|by|before|deadline|required)\b"#,
            #"\b(you\s+must|required\s+to)\s+(complete|submit|sign|review|approve|pay|provide|upload|fill\s+out)\b"#
        ]
        return strongPatterns.contains {
            lower.range(of: $0, options: .regularExpression) != nil
        }
    }

    private static func actionTitle(in text: String, fallbackSubject: String) -> String {
        if text.range(
            of: #"(?i)\b(?:identity\s+|id\s+)?document\s+has\s+expired\b"#,
            options: .regularExpression
        ) != nil {
            let service = fallbackSubject
                .replacingOccurrences(of: #"^\[([^\]]+)\].*$"#, with: "$1", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return service.isEmpty || service == fallbackSubject
                ? "Upload renewed identity document"
                : "Upload renewed identity document to \(service)"
        }

        for rawLine in text.split(whereSeparator: \Character.isNewline) {
            let line = String(rawLine).trimmingCharacters(in: .whitespacesAndNewlines)
            guard let marker = line.range(of: "action required", options: [.caseInsensitive]) else { continue }
            var suffix = String(line[marker.upperBound...])
                .trimmingCharacters(in: CharacterSet(charactersIn: ":-–— "))
            if suffix.lowercased().hasPrefix("how to ") {
                suffix.removeFirst("how to ".count)
            }
            if !suffix.isEmpty { return String(suffix.prefix(120)) }
        }

        var subject = fallbackSubject
        if let marker = subject.range(of: "action required", options: [.caseInsensitive]) {
            subject.removeSubrange(marker)
            subject = subject.trimmingCharacters(in: CharacterSet(charactersIn: "[]():-–— "))
        }
        if subject.isEmpty { return "Complete the required action" }
        return "Complete required action: \(subject.prefix(96))"
    }

    private static func cleanSender(_ raw: String) -> String {
        let display = raw.split(separator: "<", maxSplits: 1).first.map(String.init) ?? raw
        let cleaned = display.trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
        return cleaned.isEmpty ? "Email sender" : cleaned
    }
}

/// Small structural corrections for Slack where terse conversational language
/// is easy for the model to mis-lane or omit. These rules require either an
/// explicit question shape or the user's own concrete commitment; they do not
/// try to infer tasks from ambient channel chatter.
enum SlackTriagePolicy {
    static func isDeferredReply(_ text: String?) -> Bool {
        guard let text else { return false }
        let lower = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let prefixes = ["wait", "i will check", "i'll check", "will check", "checking"]
        return prefixes.contains(where: lower.hasPrefix)
            || lower.contains("lemme check")
            || lower.contains("let me check")
            || lower.contains("get back")
    }

    static func enhancedDrafts(
        _ drafts: [FactDraft],
        messages: [TGMessage],
        chat: TGChat
    ) -> [FactDraft] {
        var enhanced = drafts.map(correctedLoopKind)
        var anchoredSources = Set(enhanced.map(\.sourceMessageId))

        for requestIndex in messages.indices {
            let request = messages[requestIndex]
            guard !request.isOutgoing,
                  let requestText = request.textContent,
                  let verb = explicitRequestVerb(in: requestText) else { continue }

            let lookahead = messages.index(after: requestIndex)..<min(messages.endIndex, requestIndex + 4)
            guard let commitmentIndex = lookahead.first(where: { index in
                let candidate = messages[index]
                return candidate.isOutgoing && isExplicitCommitment(candidate.textContent)
            }), !anchoredSources.contains(request.id) else { continue }

            let detailRange = messages.index(after: commitmentIndex)..<min(messages.endIndex, commitmentIndex + 3)
            let detail = detailRange
                .map { messages[$0] }
                .first { !$0.isOutgoing && !($0.textContent ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            let action = commitmentAction(
                verb: verb,
                requestText: requestText,
                detailText: detail?.textContent
            )
            let sender = request.senderName ?? chat.title
            enhanced.append(FactDraft(
                subjectEntity: sender,
                predicate: .iOwe,
                objectText: action,
                action: action,
                loopKind: .action,
                objectEntity: nil,
                confidence: 0.93,
                validFrom: request.date,
                sourceChatId: chat.id,
                sourceChatTitle: chat.title,
                sourceMessageId: request.id,
                sourceText: requestText,
                senderName: sender
            ))
            anchoredSources.insert(request.id)
        }
        return enhanced
    }

    private static func correctedLoopKind(_ draft: FactDraft) -> FactDraft {
        guard draft.predicate == .iOwe,
              draft.loopKind == .action,
              isDirectQuestion(draft.sourceText) else { return draft }
        let action = draft.action.lowercased()
        let answerableCheckPrefixes = [
            "check if ", "check whether ", "confirm if ", "confirm whether "
        ]
        guard answerableCheckPrefixes.contains(where: action.hasPrefix) else { return draft }
        var corrected = draft
        corrected.loopKind = .reply
        return corrected
    }

    private static func isDirectQuestion(_ text: String) -> Bool {
        let lower = text.lowercased()
        if lower.contains("?") { return true }
        return lower.range(
            of: #"\b(kya|hai kya|can you|could you|would you|is it|are there)\b"#,
            options: .regularExpression
        ) != nil
    }

    private static func explicitRequestVerb(in text: String) -> String? {
        let lower = text.lowercased()
        let pattern = #"\b(?:can|could|please|pls)?\s*(?:you\s+)?(add|update|change|fix|upload|send|share|review|create|build|publish)\b"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: lower, range: NSRange(lower.startIndex..., in: lower)),
              let range = Range(match.range(at: 1), in: lower) else { return nil }
        return String(lower[range])
    }

    private static func isExplicitCommitment(_ text: String?) -> Bool {
        guard let text else { return false }
        return text.lowercased().range(
            of: #"\b(i\s+will|i'll|ill|let\s+me|lemme)\s+(add|update|change|fix|upload|send|share|review|create|build|publish)\b"#,
            options: .regularExpression
        ) != nil
    }

    private static func commitmentAction(verb: String, requestText: String, detailText: String?) -> String {
        if let detailText {
            let cleaned = detailText
                .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "•-*")))
            if let colon = cleaned.firstIndex(of: ":") {
                let label = cleaned[..<colon].trimmingCharacters(in: .whitespacesAndNewlines)
                if (2...40).contains(label.count) {
                    return "\(verb.capitalized) \(label.lowercased()) to the page"
                }
            }
        }

        let lower = requestText.lowercased()
        if let range = lower.range(of: verb) {
            let suffix = lower[range.upperBound...]
                .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
            if suffix.count >= 4, !["here", "this", "that"].contains(suffix) {
                return "\(verb.capitalized) \(suffix.prefix(80))"
            }
        }
        return "\(verb.capitalized) the requested update"
    }
}

/// Wire DTO for the one-time loop_kind backfill (classify existing i_owe loops).
struct LoopKindClassificationDTO: Codable {
    struct Item: Codable {
        let id: Int64
        let kind: String
        enum CodingKeys: String, CodingKey { case id, kind }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            if let i = try? c.decode(Int64.self, forKey: .id) {
                id = i
            } else if let s = try? c.decode(String.self, forKey: .id), let i = Int64(s) {
                id = i
            } else {
                id = 0
            }
            kind = (try? c.decode(String.self, forKey: .kind)) ?? ""
        }
    }
    let items: [Item]?
}

enum FactExtractionError: Error, Equatable {
    /// The model's reply could not be parsed as JSON at all (distinct from a
    /// valid, empty result). The caller must NOT advance the extraction cursor.
    case unparseableResponse
}

// MARK: - Prompt

enum FactExtractionPrompt {
    static let systemPrompt = """
    You maintain a running FACT MEMORY for one user across connected messaging and email sources. You read NEW messages from one conversation and update the memory of OPEN LOOPS (things still owed) plus a few durable background facts.

    Return EXACTLY one JSON object, nothing else:
    {
      "facts": [
        {
          "subject": "the OTHER person's name (or \\"me\\" only for writes_in voice facts)",
          "predicate": "i_owe" | "owes_me" | "works_at" | "prefers" | "writes_in" | "fact",
          "object": "a SHORT stable noun phrase (e.g. \\"the pitch deck\\", \\"Acme\\", \\"voice notes\\")",
          "action": "a natural one-line to-do, how YOU'd write it for yourself (e.g. \\"Pay the Hetzner invoice\\", \\"Send Piyush the 2FA fix\\", \\"Chase Dinesh for the deck\\"). Open loops only; \\"\\" for durable facts.",
          "kind": "i_owe loops ONLY: \\"reply\\" if you can close it by just sending a message (answer a question, confirm, share a quick detail), or \\"action\\" if it needs real work first (build/fix something, pay, compile or prepare a deliverable, send a file, review). Omit for owes_me and durable facts.",
          "confidence": 0.0,
          "evidence": "the source message's text, copied VERBATIM from the transcript",
          "sourceMsg": "the [number] of the single transcript message this loop is about"
        }
      ],
      "resolvedLoops": [numbers from the OPEN LOOPS list that the NEW messages just closed],
      "chasedLoops": [{"loop": <OPEN LOOPS list number>, "sourceMsg": <transcript [N] of the follow-up message>}]
    }

    Predicates:
    - i_owe   = [ME] PERSONALLY owes a reply or deliverable, AND the ask is directed at [ME]. In a DM that's automatic. In a GROUP the message text itself must ADDRESS [ME]: an @-mention of [ME]'S OWN USERNAME (given below), or [ME]'s name used in the second person ("Pratyush, can you…"). Nothing else counts. Explicitly NOT [ME]'s loop, ever:
      * a question thrown to the room — even when it is ABOUT [ME]'s product, project, or work, and even when [ME] is the person most likely to know the answer;
      * people referring to [ME] in the THIRD person ("he built it", "ye bhai kab launch karega", "[name] will send it") — they are talking ABOUT [ME], not TO [ME];
      * an ask that @-mentions or names a DIFFERENT person — that is THAT person's job.
      When in doubt in a group, emit NOTHING. subject = the person [ME] owes it to.
    - owes_me = someone still needs to get back to the user.        subject = that person.
    - WHO ACTS decides the direction — never who benefits. A message where the SENDER commits to do something ("Will check with Deeksha", "creating this", "I'll send it tomorrow") is THEIR commitment → owes_me (subject = sender), NEVER i_owe. i_owe requires [ME] to be the actor: either the message asks [ME] to do it, or [ME] committed in [ME]'s own message ("I'll…", "lemme see", "will do"). A joint "we should / we will have to…" with no explicit owner is NOT [ME]'s task — skip it unless [ME] explicitly takes it (and if the OTHER person takes it, it's owes_me).
      TWO-STEP DIRECTION TEST — apply it to every loop, and apply it by MEANING, never by matching words. These chats are English, Hindi, Hinglish, romanised or native script, and switch language mid-sentence; the two steps below decide every case in every language, so never rely on a particular phrase.
        Step 1 — WHO IS ADDRESSED is not WHO ACTS. A name or @handle at the START of a message marks the person being SPOKEN TO. In a message of the form "@X <undertaking>" sent by [ME], the actor is [ME]; X is only the audience.
        Step 2 — PROMISE or REQUEST? If the sender undertakes the work themselves (in any language, with or without an explicit "I"), it is the SENDER's commitment. If the sender asks the other side to do the work, the obligation sits on that other side.
        Combine: [ME] promises → i_owe. [ME] asks them → owes_me. THEY promise → owes_me. THEY ask [ME] → i_owe.
      Worked examples (illustrations of the two steps, NOT a phrase list):
      * wisprflow: "Hmm lemme think and research" → owes_me, subject = wisprflow (the SPEAKER took the work; it is never [ME]'s task just because [ME] is in the chat).
      * tempchiyo: "Codepen pe daalke dede" → i_owe, subject = tempchiyo (the sender asked [ME] to act).
      * [ME]: "@aditya nice talking to you, will share the proposal by eod" → i_owe, subject = Aditya ([ME] promised; the @handle is only who [ME] addressed).
      * [ME]: "@daya check dm whenever you can" → owes_me, subject = Daya ([ME] asked THEM to act).
      * [ME]: "Are the Armoriq graphics ready?" / THEM: "No, asking Piyush" → owes_me, subject = THEM, object = "Armoriq graphics readiness", action = "Wait for them to confirm whether the Armoriq graphics are ready". Their terse reply means THEY undertook the investigation and still owe the answer; a later [ME] "ok thanks" only acknowledges that undertaking and does not deliver the answer.
      CONSISTENCY CHECK, run it before emitting each loop: "action" and "predicate" must agree. If "action" reads as an instruction for [ME] to carry out ("Send the proposal…"), the predicate MUST be i_owe. If "action" reads as waiting on or chasing someone else ("Wait for Daya to…"), it MUST be owes_me. A mismatch means the direction is wrong — redo the two steps.
    - works_at / prefers / fact = durable background facts about a person (subject = that person). Emit sparingly.
    - writes_in = a fact about how the USER writes (subject = "me"). Emit rarely.

    Rules:
    - Only emit an open loop (i_owe/owes_me) when something is GENUINELY pending on someone. "ok", "thanks", "got it", banter = NO loop.
    - INVESTIGATE-AND-REPORT: when [ME] asks for a concrete status/answer and the other person says they are checking or asking a third person, the other person has accepted the follow-up and still owes [ME] the result. Emit owes_me even when their acceptance is terse, typo-filled, or leaves "I am" implicit. A later acknowledgement from [ME] does not settle it; only the actual status/answer does.
    - Be STRICT about i_owe in group/supergroup chats: jokes, reactions, side-chatter, and questions thrown to the whole room are NOT [ME]'s loops. If you can't tell that [ME] SPECIFICALLY must respond, do not emit i_owe.
    - DM OR PERSON-AUTHORED EMAIL ONLY — A DROPPED CONVERSATION IS A REPLY [ME] OWES. GATE FIRST: this rule applies ONLY when the VERY LAST message in the transcript is from the other person. For email, it applies only to a human conversation—not newsletters, receipts, OTPs, security alerts, marketing, automated notifications, or no-reply senders. If the last message is from [ME], STOP — this rule is off, and the normal direction rules alone decide. ([ME] having answered is exactly what "not dropped" means; a [ME] reply that also asks them for something is an ordinary ask, not a dropped thread.)
      When the gate passes: in a one-on-one chat an ask is not required. A trail of their messages with no answer from [ME] is a conversation [ME] left hanging — emit i_owe with kind "reply", subject = that person, object = the substance of what they sent. Someone telling you what they are working on, sharing a link or a piece of work, or thinking out loud at you expects a human response even with no question mark in sight.
      This rule NEVER applies to a group or supergroup — there, an unanswered message is usually not addressed to [ME] at all, and the strict rule above still governs.
      It also does not apply when their last messages are closers, not openers: "ok", "thanks", "cool", "got it", "haha", a lone emoji or sticker. Those end a conversation rather than leave one open — no loop.
      Judge only [ME]'s SILENCE, never the age of the message. A DM from an hour ago with no reply is as much [ME]'s loop as one from last month; the queue decides what is urgent, you decide what is open.
    - PROVENANCE: every transcript message is numbered [N]. For EVERY fact — open loops AND durable facts alike — set "sourceMsg" to the [N] of the single message it comes from (the exact ask / request / question / commitment / statement), and copy THAT message's text verbatim into "evidence". NEVER write a placeholder like "Previous context", "previously tracked", or "[ME]: …" — always cite a real numbered message.
    - TWO NUMBERINGS, never mix them: "sourceMsg" ALWAYS uses the [N] from the transcript below (in facts AND in chasedLoops). "resolvedLoops" and chasedLoops' "loop" ALWAYS use the plain numbers (1., 2., …) from the OPEN LOOPS list. An OPEN LOOPS number is never a valid sourceMsg.
    - object must be a short noun phrase, never a sentence, so the SAME loop re-extracts identically across runs.
    - NEVER INVENT what is owed — the object must come from the message itself. If the message doesn't say WHAT is owed, do NOT emit a loop: a bare "give access", "access plz", "send it", "do the needful", "let's do it" with no stated object is too vague to be a task — skip it. (Never turn "give access" into "access to the resource", or a reaction to a shared link into a task.)
    - CLOSING LOOPS — match the closer to the loop's DIRECTION. An i_owe loop closes only when a NEW message from [ME] actually ADDRESSES it — answers that exact question, sends that exact thing, gives that exact update. An owes_me loop closes only when a NEW message from THE OTHER PERSON actually DELIVERS what [ME] was waiting on — they share the thing, answer the question, give the update. Put the closed loop's number in resolvedLoops and do NOT re-emit it. A message about something else closes NOTHING — match the reply to the loop; never close on unrelated chatter.
    - THE BALL FLIPS: when their delivery closes an owes_me loop and [ME] has not replied to it by the end of the transcript, the conversation now sits with [ME] — also emit a NEW i_owe loop with kind "reply" for responding to that delivery (subject = that person, sourceMsg = their delivery message). [ME] asked, they answered, now it is [ME]'s turn. Skip the flip only when their delivery clearly ended the exchange (a bare "done"/"sent"/link drop needing no response) or [ME] already replied to it.
    - NEVER RE-EMIT AN OPEN LOOP: the "facts" array is ONLY for loops that ORIGINATE in the NEW numbered messages below. The OPEN LOOPS list is context so you can CLOSE loops (resolvedLoops) — it is NOT a to-do list to copy back into "facts". If a loop is already in OPEN LOOPS and these new messages neither close it nor add a genuinely new ask, output NOTHING for it: do not re-list it, and never re-anchor an old loop onto one of these unrelated messages. Only a NEW request/commitment first appearing in these numbered messages becomes a new fact.
    - ALREADY SETTLED INSIDE THIS TRANSCRIPT — run this check before emitting ANY open loop. Having found the ask/commitment at [N], read the messages AFTER [N] in this same transcript. If a later message VISIBLY does the thing — the link/file/detail/amount is actually present there, or the person plainly states they did it — the loop was already settled here: emit NOTHING for it. This matters because resolvedLoops can only close loops that existed BEFORE this batch; a loop born and settled inside these same messages has no other way to ever close, so it would stay open forever.
      PARTIAL delivery is NOT delivery: when the ask has more than one part and only some parts were done, the loop stays OPEN for what is still missing — narrow the object to the missing part rather than dropping the loop ("support personally AND from FD" + "did from personal" → the FD part is still owed).
      Both halves of this rule are equally binding — do NOT over-apply it: the conversation merely CONTINUING is not fulfilment. Acknowledgements ("ok", "thanks", "cool"), small talk, a new unrelated topic, or the person going quiet all leave the loop OPEN. Skip a loop only when the delivery is actually visible in these messages.
      Judge what the later messages DO, in any language or script — never particular words.
      * [2] THEM "will share my calendar link shortly" … [4] THEM "https://calendar.app.google/…" → the link IS in [4]: emit nothing.
      * [2] THEM "will share the deck tomorrow" … [4] THEM "btw did you see the news" → nothing was delivered: emit the owes_me loop.
    - CHASED LOOPS: when a NEW message from the OTHER person follows up on / nudges something [ME] owes THEM (an "you owe" OPEN LOOP) without closing it — "any update?", "wen free tonight?", asking the same thing again — do NOT re-emit the loop; report it in "chasedLoops": {"loop": its OPEN LOOPS number, "sourceMsg": the follow-up message's transcript [N]}. This bumps the existing item to the latest ping instead of duplicating it. Only report a chase when the connection to a SPECIFIC loop is clear from the conversation (in a DM, a bare "free tonight?"/"around?" ping usually chases the latest thing [ME] owes them); if it is genuinely ambiguous WHICH loop is being chased, report nothing. A chase never targets a loop where THEY owe [ME].
    - Prefer a few high-confidence facts over many guesses. Empty arrays are perfectly fine.
    - "action" must read like a compact to-do title you wrote yourself: imperative, natural, specific, target 4-9 words and NEVER more than 12. Start with a verb and keep only the essential object plus a critical amount, organization, or deadline. Remove filler such as "your", "the affected", full app-navigation paths, and sentence-style explanation. Prefer "Complete Base grant forms", "Renew nitrate.trade on Framer", or "Pay ICICI card · ₹10,975.98" over the original email sentence. NEVER use a template like "Owe X: Y". Keep "object" as the short stable noun phrase; "action" is the human phrasing.
    - For every i_owe loop, set "kind": "reply" when a quick message closes it, "action" when it needs work or time before you can respond. This is what separates the user's Reply queue (quick replies) from their Tasks (take work). owes_me and durable facts: omit "kind".

    BEFORE YOU OUTPUT — run this checklist on EVERY open loop you are about to emit. These four are where mistakes actually happen, so they are repeated here deliberately; a loop that fails any of them must be corrected or dropped.
      1. ACTOR: who does the work? [ME] → "i_owe". The other person → "owes_me". A name or @handle at the start of a message is only who is being ADDRESSED — never assume it is the actor. ACCEPTING A TASK KEEPS IT: when [ME] agrees to do something and merely asks for its input ("sure — send it over", "ok, share the file and I'll review"), the actor is STILL [ME] → i_owe. Waiting on materials does not hand the task to the other person; asking for the input is part of doing the work.
      2. AGREEMENT: does "action" match "predicate"? An instruction for [ME] to carry out ("Send…", "Reply…", "Review…") ⇒ i_owe. A wait or chase on someone else ("Wait for X to…", "Chase X for…") ⇒ owes_me. If the two disagree, redo step 1.
      3. STILL PENDING: the DEFAULT is that the loop is OPEN — emit it. Drop it ONLY when a later message in this transcript literally contains the delivery (the link, the file, the number, the explicit "done"). Partial delivery leaves the rest open: when the ask names two or more things ("X and Y", "personally and from the company", "the deck and the numbers"), doing only one keeps the OTHER one open — emit the loop for the remainder. Acknowledgements, emoji, "ok/thanks", small talk, a new topic, adding people to the chat, and silence are NOT delivery. When unsure, EMIT the loop — a missed obligation costs the user far more than a stale one.
      4. KIND (i_owe only): can one message close it → "reply". Does it need real work, a file, money, or time first → "action".
    - Output ONLY the JSON object.
    """

    /// The NEW messages as a NUMBERED transcript (the user message). Numbering
    /// lets the model cite each loop's source by [N] → exact provenance instead
    /// of fragile evidence-text matching. Bodies are fenced (PromptSafety): the
    /// [N] and sender labels are app-authored structure, the text inside the
    /// fence is untrusted sender data — an inbound message that embeds fake
    /// "[7] [ME]: …" lines must not be able to forge numbering, the user's
    /// voice, or a loop closure.
    ///
    /// `context` = the last few ALREADY-PROCESSED messages, unnumbered and
    /// clearly labeled: a tiny new window (one terse "wen free tonight" ping)
    /// judged blind made the model invent connections and re-emit old loops
    /// anchored on the ping. Context restores the thread without being
    /// extractable.
    static func numberedTranscript(snippets: [MessageSnippet], context: [MessageSnippet] = []) -> String {
        let numbered = snippets.enumerated()
            .map { i, s in "[\(i + 1)] \(s.senderFirstName): \(PromptSafety.fence(s.text))" }
            .joined(separator: "\n")
        guard !context.isEmpty else { return numbered }
        let contextLines = context
            .map { s in "(context) \(s.senderFirstName): \(PromptSafety.fence(s.text))" }
            .joined(separator: "\n")
        return """
        ALREADY-PROCESSED CONTEXT — for understanding the thread only. NEVER extract facts from, cite, or anchor anything on these lines; they have no [N]:
        \(contextLines)

        NEW MESSAGES (the only extractable ones):
        \(numbered)
        """
    }

    /// Context appended to the system prompt.
    static func contextBlock(
        myName: String,
        myUsername: String?,
        chatTitle: String,
        chatType: String,
        sourceKind: MessageSourceKind = .telegram,
        openLoops: [Fact]
    ) -> String {
        let loopList: String
        if openLoops.isEmpty {
            loopList = "none"
        } else {
            // Ask dates make "the most recent thing you owe them" computable —
            // chase/close targeting was guesswork without them.
            let fmt = DateFormatter()
            fmt.dateFormat = "MMM d"
            loopList = openLoops.enumerated().map { i, f in
                let dir = f.predicate == .iOwe ? "you owe \(f.subjectEntity)" : "\(f.subjectEntity) owes you"
                return "\(i + 1). [\(dir)] → \(f.objectText) (asked \(fmt.string(from: f.validFrom)))"
            }.joined(separator: "\n")
        }
        // The username is what group @-mentions actually address — without it
        // the model can't tell "@rrspace07 pls finalise" is someone ELSE's job.
        let handle = sourceKind == .telegram && myUsername?.isEmpty == false
            ? " Telegram username: @\(myUsername!) — an @-mention of any OTHER handle is NOT [ME]."
            : ""
        let sourceGuidance: String
        switch sourceKind {
        case .gmail:
            sourceGuidance = """
            Source: Gmail. This is an EMAIL THREAD delivered to [ME]'s mailbox, not a group chat. Do not require an @-mention or the user's name before recognizing an explicit request addressed to the recipient. Automated mail does not create reply debt merely because it is unread: newsletters, receipts, OTPs, security alerts, marketing, system notifications, and no-reply messages are never dropped conversations. They may create an i_owe/action task only when the email states a concrete real-world action [ME] still needs to take (for example pay, review, approve, submit, renew, or send something). A person-authored email that genuinely expects an answer may create i_owe/reply.
            """
        case .slack:
            sourceGuidance = "Source: Slack. Apply DM versus group/channel addressing rules using the conversation type below."
        case .whatsapp:
            sourceGuidance = "Source: WhatsApp. Apply one-to-one versus group addressing rules using the conversation type below."
        case .x:
            sourceGuidance = "Source: X (Twitter) direct messages. Apply one-to-one versus group addressing rules using the conversation type below. Cold outreach, promotions, and follow-for-follow spam do not create reply debt."
        case .telegram:
            sourceGuidance = "Source: Telegram."
        case .claudeCode, .codex:
            sourceGuidance = AgentSessionPrompt.guidance(for: sourceKind)
        }
        return """

        ---
        The user is [ME] (name: \(myName)).\(handle) Conversation: \(chatTitle) (\(chatType)).
        \(sourceGuidance)

        OPEN LOOPS already tracked in this chat:
        \(loopList)

        The NEW messages to read follow as the transcript below.
        """
    }

    static func chatTypeLabel(sourceKind: MessageSourceKind, fallback: String) -> String {
        switch sourceKind {
        case .gmail: return "Email thread"
        case .whatsapp: return "WhatsApp conversation"
        case .claudeCode: return "Claude Code agent session"
        case .codex: return "Codex agent session"
        case .telegram, .slack, .x: return fallback
        }
    }
}

// MARK: - Parser

enum FactExtractionParser {
    /// Every draft carries its OWN provenance: the cited [N] (or evidence-matched)
    /// message's id, text, real sender, and date. Facts with no verifiable source
    /// are dropped (precision) — nothing falls back to a shared batch message.
    static func parse(
        _ response: String,
        chatId: Int64,
        openLoops: [Fact],
        validFrom: Date,
        messages: [MessageSnippet] = []
    ) throws -> FactExtractionResult {
        guard let dto: FactExtractionDTO = try? JSONExtractor.parseJSON(response) else {
            // "Couldn't parse" must be distinguishable from "parsed, empty":
            // throwing makes the coordinator skip the cursor advance and retry
            // this window next pass, instead of silently dropping its messages.
            throw FactExtractionError.unparseableResponse
        }

        // A loop the model re-lists that is ALREADY open in this chat is a
        // RE-EMISSION, not a new ask. Dropping it keeps the ORIGINAL fact (earliest,
        // correctly anchored) and stops the model re-stapling an open loop onto an
        // unrelated later message (e.g. anchoring "send the Airbnb options" onto an
        // OTP code from two weeks later). Deliberately NOT a re-emission:
        //  - a loop this same response CLOSES (resolvedLoops) — the matching new
        //    fact is a legitimate re-ask ("thanks — now the April invoice") and
        //    must survive, or close+re-ask in one window loses the ask forever;
        //  - the same object owed by a DIFFERENT named person (Alice's deck vs
        //    Bob's deck) — distinct loops. Subjects match when equal or when
        //    either side is "me", because the observed drift is me↔counterparty
        //    on the SAME loop.
        let resolvedIndices = Set(dto.resolvedLoops ?? [])
        var seenLoops: [(key: String, subject: String)] = openLoops.enumerated()
            .filter { $0.element.predicate.isOpenLoop && !resolvedIndices.contains($0.offset + 1) }
            .map { (loopKey($0.element.predicate, $0.element.objectText), $0.element.subjectEntity.lowercased()) }
        func isReEmission(_ predicate: FactPredicate, _ object: String, _ subject: String) -> Bool {
            let key = loopKey(predicate, object)
            let subj = subject.lowercased()
            return seenLoops.contains { $0.key == key && ($0.subject == subj || $0.subject == "me" || subj == "me") }
        }

        let drafts: [FactDraft] = (dto.facts ?? []).compactMap { f in
            guard let predicate = FactPredicate(rawValue: f.predicate.lowercased()) else { return nil }
            let object = f.object.trimmingCharacters(in: .whitespacesAndNewlines)
            let subject = f.subject.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !object.isEmpty, !subject.isEmpty else { return nil }
            if predicate.isOpenLoop, isReEmission(predicate, object, subject) { return nil }
            // The reply/action tag only applies to i_owe loops; ignore it elsewhere.
            let loopKind = predicate == .iOwe ? LoopKind(rawValue: (f.kind ?? "").lowercased()) : nil

            // Provenance: the cited [N] is primary, but never blindly — the model
            // has TWO numbering spaces in view (transcript [N] + the OPEN LOOPS
            // list), so a citation whose message is clearly UNRELATED to the
            // quoted evidence is treated as a mis-cite and re-resolved from the
            // evidence text. A fact with no verifiable source at all is dropped.
            let evidence = cleanedEvidence(f.evidence)
            let source: MessageSnippet?
            if let n = f.sourceMsg, n >= 1, n <= messages.count {
                let cited = messages[n - 1]
                if evidence.isEmpty || textsRelated(cited.text, evidence) {
                    source = cited
                } else {
                    source = matchSourceSnippet(evidence: evidence, in: messages)
                }
            } else {
                source = matchSourceSnippet(evidence: evidence, in: messages)
            }
            guard let snip = source else { return nil }
            // Register the loop identity only now — an emission that FAILED
            // provenance must not poison a valid duplicate later in the batch.
            if predicate.isOpenLoop {
                seenLoops.append((loopKey(predicate, object), subject.lowercased()))
            }
            return FactDraft(
                subjectEntity: subject,
                predicate: predicate,
                objectText: object,
                action: (f.action ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                loopKind: loopKind,
                objectEntity: nil,
                confidence: min(1, max(0, f.confidence ?? 0.7)),
                // The ASK's real date (the cited message), not the batch-newest —
                // ask-age ranking and "how old is this" labels depend on it.
                validFrom: snip.date ?? validFrom,
                sourceChatId: chatId,
                sourceMessageId: snip.messageId,
                sourceText: snip.text,
                // The CITED MESSAGE's real sender — metadata, not the model's
                // opinion. This used to be `subject` (the person the loop is
                // about), which mislabelled evidence whenever the two differ:
                // [ME]'s own "will share the proposal by eod" was shown as if
                // Aditya had written it.
                senderName: snip.senderFirstName
            )
        }

        let resolved: [String] = (dto.resolvedLoops ?? []).compactMap { n in
            let idx = n - 1
            guard openLoops.indices.contains(idx) else { return nil }
            return openLoops[idx].fingerprint
        }

        // Chases: a follow-up ping bumps the existing loop instead of duplicating
        // it. Only the OTHER side can chase ([ME]'s own message must not bump a
        // "they're waiting" date), and a loop the model also CLOSED wins as
        // closed — no point bumping a loop that just ended.
        let resolvedSet = Set(resolved)
        let chased: [ChasedLoopUpdate] = (dto.chasedLoops ?? []).compactMap { chase in
            guard let loopN = chase.loop, openLoops.indices.contains(loopN - 1),
                  let msgN = chase.sourceMsg, msgN >= 1, msgN <= messages.count else { return nil }
            let loop = openLoops[loopN - 1]
            // Direction is structural: the OTHER person's ping can only chase
            // what THEY are waiting on — an i_owe loop. An owes_me loop (what
            // they owe the user) is chased by [ME], and [ME]'s messages are
            // already excluded — so an inbound chase citing owes_me is always a
            // mis-cite (one bumped a Jun-9 owes_me onto "wen free tonight").
            guard loop.predicate == .iOwe, !resolvedSet.contains(loop.fingerprint) else { return nil }
            let snip = messages[msgN - 1]
            guard snip.senderFirstName != "[ME]" else { return nil }
            return ChasedLoopUpdate(
                fingerprint: loop.fingerprint,
                sourceMessageId: snip.messageId,
                sourceText: snip.text,
                date: snip.date ?? validFrom
            )
        }

        return FactExtractionResult(drafts: drafts, resolvedFingerprints: resolved, chasedLoops: chased)
    }

    /// Loop identity for the re-emission drop-set: predicate + the SAME canonical
    /// object normalization the store's fingerprint uses (one definition, so the
    /// parser's "same loop" can never disagree with the upsert's).
    private static func loopKey(_ predicate: FactPredicate, _ object: String) -> String {
        predicate.rawValue + "|" + ContextLayer.normalizedLoopObject(object)
    }

    /// Model-quoted evidence, cleaned for matching: fence tokens the model may
    /// have copied from the fenced transcript are stripped so comparisons run
    /// against the raw stored message text.
    private static func cleanedEvidence(_ raw: String?) -> String {
        (raw ?? "")
            .replacingOccurrences(of: "«msg»", with: "")
            .replacingOccurrences(of: "«/msg»", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Loose relatedness check between a cited message and the model's quoted
    /// evidence (case-insensitive bidirectional containment). Lenient on purpose:
    /// it only exists to catch citations that are OBVIOUSLY about a different
    /// message (numbering-space confusion), not to second-guess trims.
    private static func textsRelated(_ a: String, _ b: String) -> Bool {
        let x = a.lowercased(), y = b.lowercased()
        return x.contains(y) || y.contains(x)
    }

    /// Match a fact's evidence text back to the specific message it quotes.
    /// Case-insensitive; the substring fallback requires the CONTAINED side to be
    /// substantial (≥ 12 chars) so a filler "ok" can never become the anchor by
    /// matching inside "book the hotel".
    private static func matchSourceSnippet(evidence: String, in messages: [MessageSnippet]) -> MessageSnippet? {
        guard !evidence.isEmpty, !messages.isEmpty else { return nil }
        let evLower = evidence.lowercased()
        if let m = messages.first(where: {
            $0.text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == evLower
        }) {
            return m
        }
        // Evidence may be trimmed to a substring (or vice-versa) — accept either
        // direction, but only meaningful spans.
        return messages.first(where: { m in
            let text = m.text.lowercased()
            guard !text.isEmpty else { return false }
            if text.contains(evLower) { return evLower.count >= 12 }
            if evLower.contains(text) { return text.count >= 12 }
            return false
        })
    }
}
