import SwiftUI

/// AP-Phone 앱이 쓰는 리모컨 화면의 공개 진입점.
/// RemoteKit 은 AllPlayerRemote 의 화면·통신 코드를 그대로 담은 모듈이고, 이 구조체만 밖으로 보인다.
public struct RemoteKitRoot: View {
    @StateObject private var app = AppModel()

    public init() {}

    public var body: some View {
        ContentView()
            .environmentObject(app)
    }
}
