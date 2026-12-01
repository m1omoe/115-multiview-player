import SwiftUI

struct LoginSheet: View {
    var isVerification: Bool = false
    var onDone: (() async -> Void)? = nil
    var body: some View { Text("login-stub") }
}
