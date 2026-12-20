import Contacts
import Foundation

/// The address-book contact a Relay account matched in contact discovery.
/// Stored only in the encrypted database; nothing here is sent anywhere.
nonisolated struct ContactLink: Codable, Sendable {
    /// `CNContact.identifier`.
    var contactId: String
    /// The contact's name as saved in Contacts.
    var name: String
    /// The contact's numbers, E.164.
    var phones: [String]
    var thumbnail: Data?
}

/// One address-book contact, read for discovery.
nonisolated struct AddressBookContact: Sendable {
    let contactId: String
    let name: String
    let emails: [String]
    /// E.164; numbers without a country code are read as the phone's own country.
    let phones: [String]
    let thumbnail: Data?

    func link() -> ContactLink {
        ContactLink(contactId: contactId, name: name, phones: phones, thumbnail: thumbnail)
    }

    /// Reads every contact with an email or a phone number. Synchronous and
    /// slow: call it off the main thread.
    static func readAll() -> [AddressBookContact] {
        let keys = [CNContactGivenNameKey, CNContactFamilyNameKey, CNContactEmailAddressesKey,
                    CNContactPhoneNumbersKey, CNContactThumbnailImageDataKey,
                    CNContactImageDataAvailableKey] as [CNKeyDescriptor]
        let country = PhoneNumbers.defaultCountry
        let request = CNContactFetchRequest(keysToFetch: keys)
        request.sortOrder = .givenName
        var contacts: [AddressBookContact] = []
        try? CNContactStore().enumerateContacts(with: request) { contact, _ in
            let emails = contact.emailAddresses.map {
                ($0.value as String).lowercased().trimmingCharacters(in: .whitespaces)
            }
            var phones: [String] = []
            for number in contact.phoneNumbers {
                if let e164 = PhoneNumbers.e164(number.value.stringValue, country: country), !phones.contains(e164) {
                    phones.append(e164)
                }
            }
            guard !emails.isEmpty || !phones.isEmpty else { return }
            let name = "\(contact.givenName) \(contact.familyName)".trimmingCharacters(in: .whitespaces)
            contacts.append(AddressBookContact(
                contactId: contact.identifier,
                name: name,
                emails: emails,
                phones: phones,
                thumbnail: contact.imageDataAvailable ? contact.thumbnailImageData : nil
            ))
        }
        return contacts
    }

    /// The links for discovery matches. `matchedIdentifiers` maps an email or
    /// E.164 number the relay matched to its account id.
    static func links(for contacts: [AddressBookContact],
                      matchedIdentifiers: [String: String]) -> [String: ContactLink] {
        var links: [String: ContactLink] = [:]
        for contact in contacts {
            for identifier in contact.emails + contact.phones {
                guard let account = matchedIdentifiers[identifier], links[account] == nil else { continue }
                links[account] = contact.link()
            }
        }
        return links
    }
}

/// The number to put on the call screen for a linked contact: one still saved
/// on that contact in Contacts, so iOS shows their card. Nil when Contacts
/// access is gone or the contact no longer has the number; a bare number on
/// the call screen would be worse than the name.
nonisolated enum ContactCallHandle {
    static func phone(for link: ContactLink) -> String? {
        guard [.authorized, .limited].contains(CNContactStore.authorizationStatus(for: .contacts)),
              let contact = try? CNContactStore().unifiedContact(
                  withIdentifier: link.contactId, keysToFetch: [CNContactPhoneNumbersKey as CNKeyDescriptor])
        else { return nil }
        let country = PhoneNumbers.defaultCountry
        let current = Set(contact.phoneNumbers.compactMap { PhoneNumbers.e164($0.value.stringValue, country: country) })
        return link.phones.first { current.contains($0) }
    }
}
