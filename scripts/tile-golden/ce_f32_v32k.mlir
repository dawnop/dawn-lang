cuda_tile.module @m {
  entry @ce_f32_v32k(%arg0: tile<ptr<f32>>, %arg1: tile<ptr<i32>>, %arg2: tile<ptr<f32>>, %arg3: tile<ptr<f32>>, %arg4: tile<i32>) {
    %0 = make_token : token
    %1 = assume div_by<16>, %arg1 : tile<ptr<i32>>
    %2 = make_tensor_view %1, shape = [64], strides = [1] : tensor_view<64xi32, strides=[1]>
    %3 = make_partition_view %2 : partition_view<tile=(1), padding_value = zero, tensor_view<64xi32, strides=[1]>, dim_map=[0]>
    %4, %5, %6 = get_tile_block_id : tile<i32>
    %7, %8 = load_view_tko weak %3[%4] token=%0 : partition_view<tile=(1), padding_value = zero, tensor_view<64xi32, strides=[1]>, dim_map=[0]>, tile<i32> -> tile<1xi32>, token
    %9 = reshape %7 : tile<1xi32> -> tile<i32>
    %10 = cmpi equal %9, %arg4, signed : tile<i32> -> tile<i1>
    %11 = if %10 -> (token) {
      %12 = constant <f32: 0.0> : tile<1xf32>
      %13 = assume div_by<16>, %arg2 : tile<ptr<f32>>
      %14 = make_tensor_view %13, shape = [64], strides = [1] : tensor_view<64xf32, strides=[1]>
      %15 = make_partition_view %14 : partition_view<tile=(1), padding_value = zero, tensor_view<64xf32, strides=[1]>, dim_map=[0]>
      %16 = store_view_tko weak %12, %15[%4] token=%0 : tile<1xf32>, partition_view<tile=(1), padding_value = zero, tensor_view<64xf32, strides=[1]>, dim_map=[0]>, tile<i32> -> token
      %17 = constant <f32: 0.0> : tile<1xf32>
      %18 = assume div_by<16>, %arg3 : tile<ptr<f32>>
      %19 = make_tensor_view %18, shape = [64], strides = [1] : tensor_view<64xf32, strides=[1]>
      %20 = make_partition_view %19 : partition_view<tile=(1), padding_value = zero, tensor_view<64xf32, strides=[1]>, dim_map=[0]>
      %21 = store_view_tko weak %17, %20[%4] token=%16 : tile<1xf32>, partition_view<tile=(1), padding_value = zero, tensor_view<64xf32, strides=[1]>, dim_map=[0]>, tile<i32> -> token
      yield %21 : token
    } else {
      %22 = constant <i32: 1024> : tile<i32>
      %23 = divi %9, %22 signed : tile<i32>
      %24 = constant <i32: 0> : tile<i32>
      %25 = constant <i32: 32> : tile<i32>
      %26 = constant <i32: 1> : tile<i32>
      %27 = constant <f32: -Infinity> : tile<f32>
      %28 = constant <f32: 0.0> : tile<f32>
      %29 = constant <f32: 0.0> : tile<f32>
      %30, %31, %32 = for %33 in (%24 to %25, step %26) : tile<i32> iter_values(%34 = %27, %35 = %28, %36 = %29) -> (tile<f32>, tile<f32>, tile<f32>) {
        %37 = assume div_by<16>, %arg0 : tile<ptr<f32>>
        %38 = make_tensor_view %37, shape = [64, 32000], strides = [32000, 1] : tensor_view<64x32000xf32, strides=[32000, 1]>
        %39 = make_partition_view %38 : partition_view<tile=(1x1024), padding_value = neg_inf, tensor_view<64x32000xf32, strides=[32000, 1]>, dim_map=[0, 1]>
        %40, %41 = load_view_tko weak %39[%4, %33] token=%0 : partition_view<tile=(1x1024), padding_value = neg_inf, tensor_view<64x32000xf32, strides=[32000, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xf32>, token
        %42 = reshape %40 : tile<1x1024xf32> -> tile<1024xf32>
        %43 = reduce %42 dim=0 identities=[-Infinity : f32] : tile<1024xf32> -> tile<f32> (%44: tile<f32>, %45: tile<f32>) {
          %46 = maxf %44, %45 : tile<f32>
          yield %46 : tile<f32>
        }
        %47 = maxf %34, %43 : tile<f32>
        %48 = subf %34, %47 rounding<nearest_even> : tile<f32>
        %49 = exp %48 : tile<f32>
        %50 = reshape %47 : tile<f32> -> tile<1x1xf32>
        %51 = broadcast %50 : tile<1x1xf32> -> tile<1x1024xf32>
        %52 = subf %40, %51 rounding<nearest_even> : tile<1x1024xf32>
        %53 = exp %52 : tile<1x1024xf32>
        %54 = reshape %53 : tile<1x1024xf32> -> tile<1024xf32>
        %55 = reduce %54 dim=0 identities=[0.0 : f32] : tile<1024xf32> -> tile<f32> (%56: tile<f32>, %57: tile<f32>) {
          %58 = addf %56, %57 rounding<nearest_even> : tile<f32>
          yield %58 : tile<f32>
        }
        %59 = mulf %35, %49 rounding<nearest_even> : tile<f32>
        %60 = addf %59, %55 rounding<nearest_even> : tile<f32>
        %61 = cmpi equal %33, %23, signed : tile<i32> -> tile<i1>
        %62 = if %61 -> (tile<f32>) {
          %63 = constant <i32: 1024> : tile<i32>
          %64 = muli %33, %63 : tile<i32>
          %65 = reshape %64 : tile<i32> -> tile<1x1xi32>
          %66 = broadcast %65 : tile<1x1xi32> -> tile<1x1024xi32>
          %67 = iota : tile<1xi32>
          %68 = reshape %67 : tile<1xi32> -> tile<1x1xi32>
          %69 = broadcast %68 : tile<1x1xi32> -> tile<1x1024xi32>
          %70 = constant <i32: 0> : tile<1x1024xi32>
          %71 = muli %69, %70 : tile<1x1024xi32>
          %72 = addi %66, %71 : tile<1x1024xi32>
          %73 = iota : tile<1024xi32>
          %74 = reshape %73 : tile<1024xi32> -> tile<1x1024xi32>
          %75 = addi %72, %74 : tile<1x1024xi32>
          %76 = reshape %9 : tile<i32> -> tile<1x1xi32>
          %77 = broadcast %76 : tile<1x1xi32> -> tile<1x1024xi32>
          %78 = cmpi equal %75, %77, signed : tile<1x1024xi32> -> tile<1x1024xi1>
          %79 = constant <i32: 32000> : tile<1x1024xi32>
          %80 = cmpi less_than %75, %79, signed : tile<1x1024xi32> -> tile<1x1024xi1>
          %81 = constant <i1: 0> : tile<1x1024xi1>
          %82 = select %78, %80, %81 : tile<1x1024xi1>, tile<1x1024xi1>
          %83 = constant <f32: 0.0> : tile<1x1024xf32>
          %84 = select %82, %40, %83 : tile<1x1024xi1>, tile<1x1024xf32>
          %85 = reshape %84 : tile<1x1024xf32> -> tile<1024xf32>
          %86 = reduce %85 dim=0 identities=[0.0 : f32] : tile<1024xf32> -> tile<f32> (%87: tile<f32>, %88: tile<f32>) {
            %89 = addf %87, %88 rounding<nearest_even> : tile<f32>
            yield %89 : tile<f32>
          }
          yield %86 : tile<f32>
        } else {
          yield %36 : tile<f32>
        }
        continue %47, %60, %62 : tile<f32>, tile<f32>, tile<f32>
      }
      %90 = log %31 : tile<f32>
      %91 = addf %30, %90 rounding<nearest_even> : tile<f32>
      %92 = subf %30, %32 rounding<nearest_even> : tile<f32>
      %93 = addf %92, %90 rounding<nearest_even> : tile<f32>
      %94 = reshape %93 : tile<f32> -> tile<1xf32>
      %95 = broadcast %94 : tile<1xf32> -> tile<1xf32>
      %96 = assume div_by<16>, %arg2 : tile<ptr<f32>>
      %97 = make_tensor_view %96, shape = [64], strides = [1] : tensor_view<64xf32, strides=[1]>
      %98 = make_partition_view %97 : partition_view<tile=(1), padding_value = zero, tensor_view<64xf32, strides=[1]>, dim_map=[0]>
      %99 = store_view_tko weak %95, %98[%4] token=%0 : tile<1xf32>, partition_view<tile=(1), padding_value = zero, tensor_view<64xf32, strides=[1]>, dim_map=[0]>, tile<i32> -> token
      %100 = reshape %91 : tile<f32> -> tile<1xf32>
      %101 = broadcast %100 : tile<1xf32> -> tile<1xf32>
      %102 = assume div_by<16>, %arg3 : tile<ptr<f32>>
      %103 = make_tensor_view %102, shape = [64], strides = [1] : tensor_view<64xf32, strides=[1]>
      %104 = make_partition_view %103 : partition_view<tile=(1), padding_value = zero, tensor_view<64xf32, strides=[1]>, dim_map=[0]>
      %105 = store_view_tko weak %101, %104[%4] token=%99 : tile<1xf32>, partition_view<tile=(1), padding_value = zero, tensor_view<64xf32, strides=[1]>, dim_map=[0]>, tile<i32> -> token
      yield %105 : token
    }
    return
  }
}
