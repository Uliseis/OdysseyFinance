import Foundation
import CoreModel

extension [CoreModel.Category] {
    // The categories an account on this side can use. `keeping` stays listed whatever its side,
    // so a picker can still show a row's current category.
    func serving(business: Bool, keeping id: UUID? = nil) -> [CoreModel.Category] {
        filter { ($0.isBusiness == true) == business || $0.id == id }
    }
}
