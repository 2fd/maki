import DBCore
import Testing

@Suite struct MongoCorpusTests {
    @Test(arguments: [
        "db.users.find()",
        "db.users.find({age: {$gt: 21, $lt: 65}, name: /^a/i}).sort({_id: -1}).limit(10)",
        "db.users.findOne({_id: ObjectId(\"65a1b2c3d4e5f60718293a4b\")});",
        "// db.users.drop()\ndb.users.find({note: \"$where\", a: '$out'})",
        "db.users.countDocuments({a: {$exists: true}})",
        "db.users.count({})",
        "db.users.distinct(\"city\", {active: true})",
        "db.users.getIndexes()",
        "db.users.find({$expr: {$gt: [\"$a\", \"$b\"]}, $or: [{a: 1}, {b: {$elemMatch: {c: 1}}}]})",
        "db.users.find({loc: {$near: {$geometry: {type: \"Point\", coordinates: [1, 2]}, $maxDistance: 10}}})",
        "db.users.find({}).hint({$natural: 1})",
        "db.users.find({ref: {$ref: 'a', $id: 1, $db: 'b'}})",
        "db.users.aggregate([{$match: {a: 1}}, {$group: {_id: \"$city\", n: {$sum: 1}}}, {$sort: {n: -1}}])",
        "db.users.aggregate([{$lookup: {from: 'orders', let: {id: '$_id'}, pipeline: [{$match: {$expr: {$eq: ['$u', '$$id']}}}], as: 'o'}}])",
        "db.users.aggregate([{$facet: {a: [{$count: 'n'}], b: [{$sample: {size: 1}}]}}, {$unionWith: {coll: 'x', pipeline: [{$limit: 1}]}}])",
        "db.users.aggregate([{$setWindowFields: {sortBy: {a: 1}, output: {r: {$rank: {}}}}}, {$project: {d: {$dateToString: {date: '$d'}}}}])",
        "db.users.aggregate([{$addFields: {x: {$mergeObjects: ['$a', '$b']}}}, {$set: {y: 1}}, {$unset: 'z'}])",
        "db.users.explain().find({a: 1})",
        "db.users.find({a: 1}).explain(\"executionStats\")",
        "db.users.explain('allPlansExecution').aggregate([{$match: {a: 1}}])",
        "show collections",
        "show dbs",
        "{find: \"users\", filter: {a: 1}, limit: 5}",
        "db.runCommand({aggregate: 1, pipeline: [{$currentOp: {}}], cursor: {}})",
        "db.runCommand({listCollections: 1, filter: {name: 'a'}})",
        "db.getCollection('a b').find()",
    ])
    func allows(_ text: String) { expectAllowed(text, .mongodb) }

    @Test(arguments: [
        Refusal("db.users.insertOne({a: 1})", "Inserts"),
        Refusal("db.users.insertMany([{a: 1}])", "Inserts"),
        Refusal("db.users.updateOne({_id: 1}, {$set: {a: 1}})", "Updates documents"),
        Refusal("db.users.updateMany({}, {$set: {a: 1}})", "every document"),
        Refusal("db.users.replaceOne({_id: 1}, {a: 1})", "Updates documents"),
        Refusal("db.users.deleteOne({_id: 1})", "Deletes documents"),
        Refusal("db.users.deleteMany({})", "every document"),
        Refusal("db.runCommand({drop: 'users'})", "Drops a collection"),
        Refusal("{dropDatabase: 1}", "Drops the database"),
        Refusal("{createIndexes: 'a', indexes: []}", "indexes"),
        Refusal("{findAndModify: 'a', query: {}, remove: true}", "Changes or deletes"),
        Refusal("{shutdown: 1}", "Stops"),
        Refusal("{killOp: 1, op: 5}", "killOp"),
        Refusal("{setParameter: 1, a: 1}", "setParameter"),
        Refusal("{mapReduce: 'a', map: 'function(){}', reduce: 'x', out: 'b'}", "recognizes"),
        Refusal("{eval: 'db.dropDatabase()'}", "recognizes"),
        Refusal("{FIND: 'users'}", "recognizes"),
        Refusal("db.users.aggregate([{$match: {}}, {$out: 'x'}])", "$out"),
        Refusal("db.users.aggregate([{$merge: {into: 'x'}}])", "$merge"),
        Refusal("db.users.aggregate([{$lookup: {from: 'a', pipeline: [{$out: 'x'}], as: 'b'}}])", "$out"),
        Refusal("db.users.aggregate([{$facet: {a: [{$unionWith: {coll: 'x', pipeline: [{$merge: 'y'}]}}]}}])", "$merge"),
        Refusal("db.users.find({$where: 'sleep(1000)'})", "JavaScript"),
        Refusal("db.users.find({$and: [{a: 1}, {$or: [{$where: 'true'}]}]})", "JavaScript"),
        Refusal("db.users.countDocuments({$where: 'true'})", "JavaScript"),
        Refusal("db.users.distinct('a', {$where: 'true'})", "JavaScript"),
        Refusal("db.users.find({$expr: {$function: {body: 'x', args: [], lang: 'js'}}})", "JavaScript"),
        Refusal("db.users.find({}, {a: {$function: {body: 'x', args: [], lang: 'js'}}})", "JavaScript"),
        Refusal("db.users.aggregate([{$group: {_id: 1, a: {$accumulator: {}}}}])", "JavaScript"),
        Refusal("db.users.find({a: {$code: 'x'}})", "JavaScript"),
        Refusal("db.users.aggregate([{$changeStream: {}}])", "$changeStream"),
        Refusal("db.users.aggregate([{$_internalInhibitOptimization: {}}])", "$_internal"),
        Refusal("db.users.aggregate([{$evil: 1}])", "$evil"),
        Refusal("db.users.find({a: {$Where: 1}})", "$Where"),
        Refusal("db.users.aggregate([], {let: {a: {$evil: 1}}})", "$evil"),
        Refusal("db.users.explain('executionStats').deleteMany({})", "read-only command"),
        Refusal("db.users.explain().updateOne({a: 1}, {$set: {b: 1}})", "read-only command"),
        Refusal("db.users.explain('executionStats').aggregate([{$out: 'x'}])", "$out"),
        Refusal("{explain: {explain: {find: 'a'}}}", "read-only command"),
        Refusal("{explain: {drop: 'a'}}", "read-only command"),
        Refusal("{explain: 'a'}", "needs a command"),
        Refusal("{explain: {find: 'a', $db: 'other'}}", "$db"),
        Refusal("{find: 'users', writeConcern: {w: 1}}", "writeConcern"),
        Refusal("{find: 'users', tailable: true, awaitData: true}", "tailable"),
        Refusal("{find: '$cmd', filter: {dropDatabase: 1}}", "name of the collection"),
        Refusal("db.getCollection('$cmd').find({dropDatabase: 1})", "name of the collection"),
        Refusal("{find: 1}", "name of the collection"),
        Refusal("{find: {a: 1}}", "name of the collection"),
        Refusal("{find: 'users', $db: 'other'}", "could not be read"),
        Refusal("db.users.drop()", "could not be read"),
        Refusal("db.users.find({}).forEach(x => db.y.insert(x))", "could not be read"),
        Refusal("db.users.find(", "could not be read"),
        Refusal("while(true) {}", "could not be read"),
        Refusal("db.users.find(); db.runCommand({drop: 'users'})", "Drops a collection"),
        Refusal("db.users.find()\ndb.a.find()", "one statement"),
        Refusal("", "no statement"),
    ])
    func refuses(_ refusal: Refusal) { expectRefused(refusal.text, .mongodb, because: refusal.reason) }

    @Test func refusesNamesWithZeroBytes() {
        // Encoded without care, the rest of the name would become another field.
        expectRefused(#"db.users.find({"a\u0000b": 1})"#, .mongodb, because: "could not be read")
        expectRefused(#"db.getCollection("a\u0000").find()"#, .mongodb, because: "could not be read")
        expectRefused(#"{find: "a\u0000b"}"#, .mongodb, because: "name of the collection")
    }

    @Test func acceptsDeepNesting() {
        let text = "db.a.find({a: " + String(repeating: "[", count: 90) + "{$where: 'x'}" + String(repeating: "]", count: 90) + "})"
        expectRefused(text, .mongodb, because: "JavaScript")
    }
}
