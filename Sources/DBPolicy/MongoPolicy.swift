import DBCore
import DBLanguage

/// Decides from the command document that will run (RO-6, RO-7), at every depth.
enum MongoPolicy {
    static func assess(_ text: String) -> (findings: Findings, count: Int) {
        var findings = Findings()
        do {
            let commands = try MongoQueryParser.parseAll(text)
            for command in commands { check(command.body, &findings) }
            return (findings, commands.count)
        } catch {
            findings.refuseUnreadable(error)
            return (findings, StatementSplitter.split(text, language: .mongo).count)
        }
    }

    private static func check(_ body: MongoDocument, _ findings: inout Findings) {
        let name = body.first?.key ?? ""
        if name == "explain" {
            checkFields(of: body, name, &findings)
            guard let inner = body.first?.value.documentValue, let innerName = inner.first?.key else {
                return findings.refuse("explain needs a command.", kind: .unknown)
            }
            guard ["find", "aggregate", "count", "distinct"].contains(innerName) else {
                // The server never applies the changes of an explained command.
                let isKnown = writes[innerName] != nil
                return findings.refuse("explain is only allowed for a read-only command.", kind: isKnown ? .read : .unknown)
            }
            checkRead(inner, innerName, &findings)
        } else if readCommands[name] != nil {
            checkRead(body, name, &findings)
        } else {
            checkChange(body, name, &findings)
        }
        walk(body, isRead: readCommands[name] != nil, &findings)
    }

    // MARK: Reads

    /// Read commands and every field they accept. Others, such as `writeConcern` or `$db`, are refused.
    private static let readCommands: [String: Set<String>] = [
        "find": words("""
            find filter sort projection hint skip limit batchSize singleBatch comment maxTimeMS readConcern max min returnKey showRecordId
            allowPartialResults collation allowDiskUse let
            """),
        "aggregate": words("""
            aggregate pipeline explain allowDiskUse cursor maxTimeMS bypassDocumentValidation readConcern collation hint comment let
            """),
        "count": words("count query limit skip hint readConcern collation comment maxTimeMS"),
        "distinct": words("distinct key query readConcern collation comment hint maxTimeMS"),
        "listCollections": words("listCollections filter nameOnly authorizedCollections comment cursor maxTimeMS"),
        "listIndexes": words("listIndexes cursor comment maxTimeMS"),
        "listDatabases": words("listDatabases filter nameOnly authorizedDatabases comment maxTimeMS"),
        "explain": words("explain verbosity comment maxTimeMS"),
    ]

    private static func checkRead(_ body: MongoDocument, _ name: String, _ findings: inout Findings) {
        checkFields(of: body, name, &findings)
        switch body.first?.value {
        // Legacy servers run what is sent to `$cmd` as a command.
        case .string(let collection)? where !collection.isEmpty && !collection.utf8.contains(where: { $0 == 0 || $0 == UInt8(ascii: "$") }): break
        case .int32?, .int64?, .double?, .bool?:
            guard ["aggregate", "listCollections", "listDatabases"].contains(name) else { fallthrough }
        default: findings.refuse("The name of the collection is not valid.", kind: .unknown)
        }
    }

    private static func checkFields(of body: MongoDocument, _ name: String, _ findings: inout Findings) {
        for field in body where readCommands[name]?.contains(field.key) != true {
            findings.refuse("“\(printable(field.key))” is not a known option of \(name).", kind: .unknown)
        }
    }

    // MARK: Every depth

    /// Visits every key of every document. The position does not matter: no name in `safeOperators` has effects anywhere.
    private static func walk(_ body: MongoDocument, isRead: Bool, _ findings: inout Findings) {
        // The first field is the name of the command and the others were compared with a list. A stack instead of recursion: nested
        // text must not exhaust the small stacks of concurrency threads.
        var pending = [MongoValue.document(body)]
        while let value = pending.popLast() {
            switch value {
            case .document(let document):
                for field in document {
                    checkKey(field.key, isRead: isRead, &findings)
                    pending.append(field.value)
                }
            case .array(let elements): pending.append(contentsOf: elements)
            case .javascript, .javascriptWithScope: refuseJavaScript(&findings)
            default: break
            }
        }
    }

    private static func checkKey(_ key: String, isRead: Bool, _ findings: inout Findings) {
        switch key {
        case "$where", "$function", "$accumulator": refuseJavaScript(&findings)
        case "$out" where isRead: findings.refuseEffect("$out replaces a collection with the result.", kind: .write, isDestructive: true)
        case "$merge" where isRead: findings.refuseEffect("$merge writes the result into a collection.", kind: .write, action: .update)
        case _ where isRead && key.utf8.first == UInt8(ascii: "$") && !safeOperators.contains(key):
            findings.refuse("\(printable(key)) is not in the list of read-only operators.", kind: .unknown)
        default: break
        }
    }

    private static func refuseJavaScript(_ findings: inout Findings) {
        findings.refuseEffect("Runs JavaScript on the server.", kind: .unknown)
    }

    /// Stages, query operators, expressions and accumulators without effects. `$changeStream` is out because it waits for changes.
    private static let safeOperators = words("""
        $addFields $bucket $bucketAuto $collStats $count $currentOp $densify $documents $facet $fill $geoNear $graphLookup $group $indexStats $limit
        $listClusterCatalog $listLocalSessions $listSampledQueries $listSearchIndexes $listSessions $lookup $match $planCacheStats $project
        $querySettings $queryStats $rankFusion $redact $replaceRoot $replaceWith $sample $score $scoreFusion $search $searchMeta $set
        $setWindowFields $shardedDataDistribution $skip $sort $sortByCount $unionWith $unset $unwind $vectorSearch

        $eq $ne $gt $gte $lt $lte $in $nin $and $or $not $nor $exists $type $expr $jsonSchema $mod $regex $options $text $language $caseSensitive
        $diacriticSensitive $all $elemMatch $size $bitsAllClear $bitsAllSet $bitsAnyClear $bitsAnySet $comment $natural $meta $slice
        $geoIntersects $geoWithin $near $nearSphere $box $center $centerSphere $geometry $maxDistance $minDistance $polygon $uniqueDocs $ref $id $db

        $abs $add $ceil $divide $exp $floor $ln $log $log10 $multiply $pow $round $sigmoid $sqrt $subtract $trunc $arrayElemAt $arrayToObject $bottom
        $bottomN $concatArrays $filter $first $firstN $indexOfArray $isArray $last $lastN $map $maxN $minN $objectToArray $range $reduce $reverseArray
        $sortArray $top $topN $zip $bitAnd $bitNot $bitOr $bitXor $cmp $cond $ifNull $switch $binarySize $bsonSize $dateAdd $dateDiff $dateFromParts
        $dateFromString $dateSubtract $dateToParts $dateToString $dateTrunc $dayOfMonth $dayOfWeek $dayOfYear $hour $isoDayOfWeek $isoWeek
        $isoWeekYear $millisecond $minute $month $second $toDate $week $year $avg $max $median $min $percentile $stdDevPop $stdDevSamp $literal
        $createObjectId $getField $hash $hexHash $rand $sampleRate $toHashedIndexKey $mergeObjects $setField $unsetField $allElementsTrue
        $anyElementTrue $setDifference $setEquals $setIntersection $setIsSubset $setUnion $concat $indexOfBytes $indexOfCP $ltrim $regexFind
        $regexFindAll $regexMatch $replaceOne $replaceAll $rtrim $split $strLenBytes $strLenCP $strcasecmp $substr $substrBytes $substrCP $toLower
        $toString $trim $toUpper $encStrContains $encStrEndsWith $encStrNormalizedEq $encStrStartsWith $tsIncrement $tsSecond $sin $cos $tan $asin
        $acos $atan $atan2 $asinh $acosh $atanh $sinh $cosh $tanh $degreesToRadians $radiansToDegrees $convert $isNumber $toArray $toBool $toDecimal
        $toDouble $toInt $toLong $toObject $toObjectId $toUUID $let $similarityCosine $similarityDotProduct $similarityEuclidean

        $addToSet $push $sum $covariancePop $covarianceSamp $denseRank $derivative $documentNumber $expMovingAvg $integral $linearFill $locf
        $minMaxScaler $rank $shift
        """)

    // MARK: Writes

    private static let writes: [String: (message: String, kind: StatementKind, isDestructive: Bool)] = [
        "insert": ("Inserts documents.", .write, false),
        "update": ("Updates documents.", .write, false),
        "delete": ("Deletes documents.", .write, false),
        "findAndModify": ("Changes or deletes a document.", .write, false),
        "findandmodify": ("Changes or deletes a document.", .write, false),
        "bulkWrite": ("Writes documents.", .write, false),
        "create": ("Creates a collection or a view.", .schemaChange, false),
        "createIndexes": ("Creates indexes.", .schemaChange, false),
        "collMod": ("Changes the options of a collection.", .schemaChange, false),
        "renameCollection": ("Renames a collection.", .schemaChange, false),
        "createSearchIndexes": ("Creates search indexes.", .schemaChange, false),
        "updateSearchIndex": ("Changes a search index.", .schemaChange, false),
        "dropSearchIndex": ("Drops a search index.", .schemaChange, true),
        "drop": ("Drops a collection and its documents.", .schemaChange, true),
        "dropDatabase": ("Drops the database and everything in it.", .schemaChange, true),
        "dropIndexes": ("Drops indexes.", .schemaChange, true),
        "deleteIndexes": ("Drops indexes.", .schemaChange, true),
        "convertToCapped": ("Converts a collection and can delete documents.", .schemaChange, true),
        "shutdown": ("Stops the server.", .administration, true),
        "dropUser": ("Changes who can access the server.", .administration, true),
        "dropRole": ("Changes who can access the server.", .administration, true),
        "dropAllUsersFromDatabase": ("Changes who can access the server.", .administration, true),
        "dropAllRolesFromDatabase": ("Changes who can access the server.", .administration, true),
    ]

    private static let administration = words("""
        abortTransaction commitTransaction compact createRole createUser enableSharding endSessions fsync fsyncUnlock getMore grantPrivilegesToRole
        grantRolesToRole grantRolesToUser killAllSessions killCursors killOp killSessions logRotate moveChunk moveCollection movePrimary
        profile refineCollectionShardKey reIndex replSetFreeze replSetInitiate replSetReconfig replSetStepDown reshardCollection
        revokePrivilegesFromRole revokeRolesFromRole revokeRolesFromUser setFeatureCompatibilityVersion setParameter shardCollection
        setClusterParameter unshardCollection updateRole updateUser validate
        """)

    /// It says no when in doubt, as with `collMod`, which can give an expiration to the documents that are there.
    private static func deletesNothing(_ body: MongoDocument, _ name: String) -> Bool {
        switch name {
        case "insert", "update", "renameCollection", "createSearchIndexes", "updateSearchIndex": true
        case "findAndModify", "findandmodify": !body.contains { $0.key == "remove" && $0.value != false }
        case "create": !body.contains { $0.key == "expireAfterSeconds" }
        // The server deletes the documents that such an index says.
        case "createIndexes": !(body["indexes"]?.arrayValue ?? []).contains { $0.documentValue?.contains { $0.key == "expireAfterSeconds" } ?? true }
        default: false
        }
    }

    private static func checkChange(_ body: MongoDocument, _ name: String, _ findings: inout Findings) {
        if let effect = writes[name] {
            findings.refuseEffect(effect.message, kind: effect.kind, action: deletesNothing(body, name) ? .update : .delete, isDestructive: effect.isDestructive)
        } else if administration.contains(name) {
            findings.refuseEffect("\(name) can change the server.", kind: .administration)
        } else {
            findings.refuseEffect("“\(printable(name))” is not a command this app recognizes.", kind: .unknown)
        }
        let changesAll: (String, (MongoDocument) -> Bool) -> Bool = { list, matches in
            (body[list]?.arrayValue ?? []).contains { entry in entry.documentValue.map { matches($0) && $0["q"]?.documentValue?.isEmpty == true } ?? false }
        }
        if name == "delete", changesAll("deletes", { $0["limit"]?.integerValue != 1 }) {
            findings.refuseEffect("Deletes every document: the filter is empty.", kind: .write, isDestructive: true)
        }
        if name == "update", changesAll("updates", { $0["multi"] == true }) {
            findings.refuseEffect("Updates every document: the filter is empty.", kind: .write, isDestructive: true)
        }
        if name == "renameCollection", body["dropTarget"].map({ $0 != false && $0 != .null }) ?? false {
            findings.refuseEffect("Drops the collection that has the new name.", kind: .schemaChange, isDestructive: true)
        }
    }
}
