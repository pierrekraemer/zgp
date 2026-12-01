#pragma once

#include "ceigen_types.h"

#ifdef __cplusplus
extern "C" {
#endif /* __cplusplus */

typedef struct CEigenFactorizedDenseMatrix CEigenFactorizedDenseMatrix;

void ceigen_solveDenseLeastSquares(const ceigen_scalar *matA,
                                   const ceigen_scalar *b, ceigen_scalar *x,
                                   ceigen_index rows, ceigen_index cols);

CEigenFactorizedDenseMatrix *
ceigen_factorizeSymmetricDenseMatrix(const ceigen_scalar *mat,
                                     ceigen_index size);
void ceigen_solveWithFactorizedDenseMatrix(
    const CEigenFactorizedDenseMatrix *solver, const ceigen_scalar *b,
    ceigen_scalar *x, ceigen_index size);
void ceigen_destroyFactorizedDenseMatrix(CEigenFactorizedDenseMatrix *solver);

#ifdef __cplusplus
}
#endif /* __cplusplus */
