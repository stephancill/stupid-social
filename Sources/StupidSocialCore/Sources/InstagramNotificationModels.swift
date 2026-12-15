import Foundation

struct InstagramActivityResponse: Decodable {
    struct Payload: Decodable {
        let inbox: InstagramActivityInbox?

        enum CodingKeys: String, CodingKey {
            case inbox = "xdt_activity_inbox"
        }
    }

    struct ResponseError: Decodable {
        let message: String?
    }

    let data: Payload?
    let errors: [ResponseError]?
}

struct InstagramActivityInbox: Decodable {
    let newStories: [InstagramNewsStory]?
    let oldStories: [InstagramNewsStory]?

    enum CodingKeys: String, CodingKey {
        case newStories = "new_stories"
        case oldStories = "old_stories"
    }
}

struct InstagramNewsStory: Decodable {
    let pk: String
    let notifName: String
    let args: InstagramNewsStoryArgs

    enum CodingKeys: String, CodingKey {
        case pk
        case notifName = "notif_name"
        case args
    }
}

struct InstagramNewsStoryArgs: Decodable {
    let richText: String?
    let profileId: String?
    let profileName: String?
    let profileImage: String?
    let users: [InstagramActivityUser]?
    let timestamp: Double?
    let media: InstagramActivityMedia?
    let destination: String?

    enum CodingKeys: String, CodingKey {
        case richText = "rich_text"
        case profileId = "profile_id"
        case profileName = "profile_name"
        case profileImage = "profile_image"
        case users
        case timestamp
        case media
        case destination
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        richText = try container.decodeIfPresent(String.self, forKey: .richText)
        profileId = try container.decodeFlexibleStringIfPresent(forKey: .profileId)
        profileName = try container.decodeIfPresent(String.self, forKey: .profileName)
        profileImage = try container.decodeIfPresent(String.self, forKey: .profileImage)
        users = try container.decodeIfPresent([InstagramActivityUser].self, forKey: .users)
        timestamp = try container.decodeIfPresent(Double.self, forKey: .timestamp)
        media = try container.decodeIfPresent(InstagramActivityMedia.self, forKey: .media)
        destination = try container.decodeIfPresent(String.self, forKey: .destination)
    }
}

struct InstagramActivityMedia: Decodable {
    struct Image: Decodable {
        let url: String?
    }

    let id: String?
    let image: Image?
}

struct InstagramActivityUser: Decodable {
    let pk: String?
    let profilePicUrl: String?

    enum CodingKeys: String, CodingKey {
        case pk
        case profilePicUrl = "profile_pic_url"
    }
}

struct InstagramDirectViewer: Decodable {
    let pk: String
    let username: String
    let fullName: String?
    let profilePicUrl: String?

    enum CodingKeys: String, CodingKey {
        case pk
        case username
        case fullName = "full_name"
        case profilePicUrl = "profile_pic_url"
        case id
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let pk = try container.decodeFlexibleStringIfPresent(forKey: .pk) {
            self.pk = pk
        } else {
            pk = try container.decodeFlexibleString(forKey: .id)
        }
        username = try container.decode(String.self, forKey: .username)
        fullName = try container.decodeIfPresent(String.self, forKey: .fullName)
        profilePicUrl = try container.decodeIfPresent(String.self, forKey: .profilePicUrl)
    }
}

struct InstagramStatusResponse: Decodable {
    let status: String?
}

struct InstagramDeleteMediaResponse: Decodable {
    let status: String?
    let didDelete: Bool?

    enum CodingKeys: String, CodingKey {
        case status
        case didDelete = "did_delete"
    }
}

struct InstagramErrorResponse: Decodable {
    let message: String?
    let status: String?
}

extension KeyedDecodingContainer {
    func decodeFlexibleString(forKey key: Key) throws -> String {
        if let string = try? decode(String.self, forKey: key) { return string }
        if let int = try? decode(Int64.self, forKey: key) { return String(int) }
        if let uint = try? decode(UInt64.self, forKey: key) { return String(uint) }
        throw DecodingError.typeMismatch(String.self, DecodingError.Context(codingPath: codingPath + [key], debugDescription: "Expected string-like value"))
    }

    func decodeFlexibleStringIfPresent(forKey key: Key) throws -> String? {
        guard contains(key), try !decodeNil(forKey: key) else { return nil }
        return try decodeFlexibleString(forKey: key)
    }
}
