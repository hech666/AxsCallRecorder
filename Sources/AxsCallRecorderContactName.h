#pragma once
#import <Contacts/Contacts.h>
// The injected host owns Contacts authorization. Never prompt without the host's
// privacy usage declaration and never bypass TCC; unavailable access means number only.
static NSString *AxsCallRecorderContactName(NSString *number) {
    if (!number.length || number.length>128 ||
        [CNContactStore authorizationStatusForEntityType:CNEntityTypeContacts]!=CNAuthorizationStatusAuthorized) return nil;
    @try {
        CNContactStore *store=[CNContactStore new];
        NSPredicate *predicate=[CNContact predicateForContactsMatchingPhoneNumber:[CNPhoneNumber phoneNumberWithStringValue:number]];
        NSArray *keys=@[[CNContactFormatter descriptorForRequiredKeysForStyle:CNContactFormatterStyleFullName]];
        NSArray<CNContact *> *contacts=[store unifiedContactsMatchingPredicate:predicate keysToFetch:keys error:NULL];
        // A shared number can belong to several contacts. Do not choose one arbitrarily.
        if (contacts.count!=1) return nil;
        NSString *name=[CNContactFormatter stringFromContact:contacts.firstObject style:CNContactFormatterStyleFullName];
        return name.length<=256 ? name : nil;
    } @catch (__unused NSException *exception) { return nil; }
}
