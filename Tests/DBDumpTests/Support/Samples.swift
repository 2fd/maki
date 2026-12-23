import CryptoKit
import DBCore
import DBLanguage
import Foundation
@testable import DBMongo

/// Small dumps of each engine, as their tools write them.
enum Samples {
    static let postgres = """
        --
        -- PostgreSQL database dump
        --
        -- Dumped from database version 16.2
        SET client_encoding = 'UTF8';
        CREATE TABLE public.users (
            id integer,
            name text
        );
        ALTER TABLE public.users OWNER TO ana;
        COPY public.users (id, name) FROM stdin;
        1\tana; it's
        2\t\\N
        \\.
        --
        -- PostgreSQL database dump complete
        --

        """

    static let mysql = """
        -- MySQL dump 10.13  Distrib 8.4.0, for macos14 (arm64)
        --
        -- Host: localhost    Database: shop
        -- Server version\t8.4.0
        /*!40101 SET NAMES utf8mb4 */;
        DROP TABLE IF EXISTS `users`;
        CREATE TABLE `users` (
          `id` int NOT NULL AUTO_INCREMENT,
          PRIMARY KEY (`id`)
        ) ENGINE=InnoDB;
        INSERT INTO `users` VALUES (1),(2);
        -- Dump completed on 2026-01-02  3:04:05

        """

    /// `docs/redis-dump.md`
    static let redis: String = {
        let start = """
            {"format":"redisdump","version":1,"product":"Redis","serverVersion":"7.4.0","database":0,"clusterNode":false,"createdAt":"2026-01-02T03:04:05Z"}
            {"key":"YQ==","type":"string","expiresAt":null,"size":2,"value":"AAE="}
            {"end":true,"keys":1,"leftOut":0,
            """
        return start + #""sha256":"\#(SHA256.hash(data: Data(start.utf8)).map { String(format: "%02x", $0) }.joined())"}"# + "\n"
    }()

    /// The first bytes of a custom archive of `pg_dump` 17. Only its tools read the rest.
    static let archive = Data("PGDMP".utf8) + Data([1, 16, 0, 4, 8, 1, 0, 0, 0, 0])

    static func mongo(database: String = "shop", collections: [String] = ["users"]) throws -> Data {
        var bytes: [UInt8] = [0x6D, 0xE2, 0x99, 0x81]
        let end: [UInt8] = [0xFF, 0xFF, 0xFF, 0xFF]
        bytes += try BSONEncoder.encode(["concurrent_collections": 1, "version": "0.1", "server_version": "8.0.4", "tool_version": "100.10.0"])
        for name in collections {
            bytes += try BSONEncoder.encode(["db": .string(database), "collection": .string(name), "metadata": "", "size": 0, "type": "collection"])
        }
        bytes += end
        for name in collections {
            bytes += try BSONEncoder.encode(["db": .string(database), "collection": .string(name), "EOF": true, "CRC": .int64(0)]) + end
        }
        return Data(bytes)
    }

    static func tar(of name: String) -> Data {
        var header = Data(count: 1024)
        header.replaceSubrange(0..<name.utf8.count, with: name.utf8)
        header.replaceSubrange(257..<262, with: "ustar".utf8)
        return header
    }
}
