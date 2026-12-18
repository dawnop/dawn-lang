cuda_tile.module @m {
  entry @ce_bf16_v32k(%arg0: tile<ptr<bf16>>, %arg1: tile<ptr<i32>>, %arg2: tile<ptr<f32>>, %arg3: tile<ptr<f32>>, %arg4: tile<i32>) {
    %0 = make_token : token
    %1 = assume div_by<16>, %arg1 : tile<ptr<i32>>
    %2 = make_tensor_view %1, shape = [128], strides = [1] : tensor_view<128xi32, strides=[1]>
    %3 = make_partition_view %2 : partition_view<tile=(1), padding_value = zero, tensor_view<128xi32, strides=[1]>, dim_map=[0]>
    %4, %5, %6 = get_tile_block_id : tile<i32>
    %7, %8 = load_view_tko weak %3[%4] token=%0 : partition_view<tile=(1), padding_value = zero, tensor_view<128xi32, strides=[1]>, dim_map=[0]>, tile<i32> -> tile<1xi32>, token
    %9 = reshape %7 : tile<1xi32> -> tile<i32>
    %10 = cmpi equal %9, %arg4, signed : tile<i32> -> tile<i1>
    %11 = if %10 -> (token) {
      %12 = constant <f32: 0.0> : tile<1xf32>
      %13 = assume div_by<16>, %arg2 : tile<ptr<f32>>
      %14 = make_tensor_view %13, shape = [128], strides = [1] : tensor_view<128xf32, strides=[1]>
      %15 = make_partition_view %14 : partition_view<tile=(1), padding_value = zero, tensor_view<128xf32, strides=[1]>, dim_map=[0]>
      %16 = store_view_tko weak %12, %15[%4] token=%0 : tile<1xf32>, partition_view<tile=(1), padding_value = zero, tensor_view<128xf32, strides=[1]>, dim_map=[0]>, tile<i32> -> token
      %17 = constant <f32: 0.0> : tile<1xf32>
      %18 = assume div_by<16>, %arg3 : tile<ptr<f32>>
      %19 = make_tensor_view %18, shape = [128], strides = [1] : tensor_view<128xf32, strides=[1]>
      %20 = make_partition_view %19 : partition_view<tile=(1), padding_value = zero, tensor_view<128xf32, strides=[1]>, dim_map=[0]>
      %21 = store_view_tko weak %17, %20[%4] token=%16 : tile<1xf32>, partition_view<tile=(1), padding_value = zero, tensor_view<128xf32, strides=[1]>, dim_map=[0]>, tile<i32> -> token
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
        %37 = assume div_by<16>, %arg0 : tile<ptr<bf16>>
        %38 = make_tensor_view %37, shape = [128, 32000], strides = [32000, 1] : tensor_view<128x32000xbf16, strides=[32000, 1]>
        %39 = make_partition_view %38 : partition_view<tile=(1x1024), padding_value = neg_inf, tensor_view<128x32000xbf16, strides=[32000, 1]>, dim_map=[0, 1]>
        %40, %41 = load_view_tko weak %39[%4, %33] token=%0 : partition_view<tile=(1x1024), padding_value = neg_inf, tensor_view<128x32000xbf16, strides=[32000, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xbf16>, token
        %42 = ftof %40 rounding<nearest_even> : tile<1x1024xbf16> -> tile<1x1024xf32>
        %43 = reshape %42 : tile<1x1024xf32> -> tile<1024xf32>
        %44 = reduce %43 dim=0 identities=[-Infinity : f32] : tile<1024xf32> -> tile<f32> (%45: tile<f32>, %46: tile<f32>) {
          %47 = maxf %45, %46 : tile<f32>
          yield %47 : tile<f32>
        }
        %48 = maxf %34, %44 : tile<f32>
        %49 = subf %34, %48 rounding<nearest_even> : tile<f32>
        %50 = exp %49 : tile<f32>
        %51 = reshape %48 : tile<f32> -> tile<1x1xf32>
        %52 = broadcast %51 : tile<1x1xf32> -> tile<1x1024xf32>
        %53 = subf %42, %52 rounding<nearest_even> : tile<1x1024xf32>
        %54 = exp %53 : tile<1x1024xf32>
        %55 = reshape %54 : tile<1x1024xf32> -> tile<1024xf32>
        %56 = reduce %55 dim=0 identities=[0.0 : f32] : tile<1024xf32> -> tile<f32> (%57: tile<f32>, %58: tile<f32>) {
          %59 = addf %57, %58 rounding<nearest_even> : tile<f32>
          yield %59 : tile<f32>
        }
        %60 = mulf %35, %50 rounding<nearest_even> : tile<f32>
        %61 = addf %60, %56 rounding<nearest_even> : tile<f32>
        %62 = cmpi equal %33, %23, signed : tile<i32> -> tile<i1>
        %63 = if %62 -> (tile<f32>) {
          %64 = constant <i32: 1024> : tile<i32>
          %65 = muli %33, %64 : tile<i32>
          %66 = reshape %65 : tile<i32> -> tile<1x1xi32>
          %67 = broadcast %66 : tile<1x1xi32> -> tile<1x1024xi32>
          %68 = iota : tile<1xi32>
          %69 = reshape %68 : tile<1xi32> -> tile<1x1xi32>
          %70 = broadcast %69 : tile<1x1xi32> -> tile<1x1024xi32>
          %71 = constant <i32: 0> : tile<1x1024xi32>
          %72 = muli %70, %71 : tile<1x1024xi32>
          %73 = addi %67, %72 : tile<1x1024xi32>
          %74 = iota : tile<1024xi32>
          %75 = reshape %74 : tile<1024xi32> -> tile<1x1024xi32>
          %76 = addi %73, %75 : tile<1x1024xi32>
          %77 = reshape %9 : tile<i32> -> tile<1x1xi32>
          %78 = broadcast %77 : tile<1x1xi32> -> tile<1x1024xi32>
          %79 = cmpi equal %76, %78, signed : tile<1x1024xi32> -> tile<1x1024xi1>
          %80 = constant <i32: 32000> : tile<1x1024xi32>
          %81 = cmpi less_than %76, %80, signed : tile<1x1024xi32> -> tile<1x1024xi1>
          %82 = constant <i1: 0> : tile<1x1024xi1>
          %83 = select %79, %81, %82 : tile<1x1024xi1>, tile<1x1024xi1>
          %84 = constant <f32: 0.0> : tile<1x1024xf32>
          %85 = select %83, %42, %84 : tile<1x1024xi1>, tile<1x1024xf32>
          %86 = reshape %85 : tile<1x1024xf32> -> tile<1024xf32>
          %87 = reduce %86 dim=0 identities=[0.0 : f32] : tile<1024xf32> -> tile<f32> (%88: tile<f32>, %89: tile<f32>) {
            %90 = addf %88, %89 rounding<nearest_even> : tile<f32>
            yield %90 : tile<f32>
          }
          yield %87 : tile<f32>
        } else {
          yield %36 : tile<f32>
        }
        continue %48, %61, %63 : tile<f32>, tile<f32>, tile<f32>
      }
      %91 = log %31 : tile<f32>
      %92 = addf %30, %91 rounding<nearest_even> : tile<f32>
      %93 = subf %30, %32 rounding<nearest_even> : tile<f32>
      %94 = addf %93, %91 rounding<nearest_even> : tile<f32>
      %95 = reshape %94 : tile<f32> -> tile<1xf32>
      %96 = broadcast %95 : tile<1xf32> -> tile<1xf32>
      %97 = assume div_by<16>, %arg2 : tile<ptr<f32>>
      %98 = make_tensor_view %97, shape = [128], strides = [1] : tensor_view<128xf32, strides=[1]>
      %99 = make_partition_view %98 : partition_view<tile=(1), padding_value = zero, tensor_view<128xf32, strides=[1]>, dim_map=[0]>
      %100 = store_view_tko weak %96, %99[%4] token=%0 : tile<1xf32>, partition_view<tile=(1), padding_value = zero, tensor_view<128xf32, strides=[1]>, dim_map=[0]>, tile<i32> -> token
      %101 = reshape %92 : tile<f32> -> tile<1xf32>
      %102 = broadcast %101 : tile<1xf32> -> tile<1xf32>
      %103 = assume div_by<16>, %arg3 : tile<ptr<f32>>
      %104 = make_tensor_view %103, shape = [128], strides = [1] : tensor_view<128xf32, strides=[1]>
      %105 = make_partition_view %104 : partition_view<tile=(1), padding_value = zero, tensor_view<128xf32, strides=[1]>, dim_map=[0]>
      %106 = store_view_tko weak %102, %105[%4] token=%100 : tile<1xf32>, partition_view<tile=(1), padding_value = zero, tensor_view<128xf32, strides=[1]>, dim_map=[0]>, tile<i32> -> token
      yield %106 : token
    }
    return
  }
}
