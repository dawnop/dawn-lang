cuda_tile.module @m {
  entry @ce_smooth_bf16_v50257(%arg0: tile<ptr<bf16>>, %arg1: tile<ptr<i32>>, %arg2: tile<ptr<f32>>, %arg3: tile<ptr<f32>>, %arg4: tile<i32>, %arg5: tile<f32>) {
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
      %25 = constant <i32: 50> : tile<i32>
      %26 = constant <i32: 1> : tile<i32>
      %27 = constant <f32: -Infinity> : tile<f32>
      %28 = constant <f32: 0.0> : tile<f32>
      %29 = constant <f32: 0.0> : tile<f32>
      %30 = constant <f32: 0.0> : tile<f32>
      %31, %32, %33, %34 = for %35 in (%24 to %25, step %26) : tile<i32> iter_values(%36 = %27, %37 = %28, %38 = %29, %39 = %30) -> (tile<f32>, tile<f32>, tile<f32>, tile<f32>) {
        %40 = assume div_by<16>, %arg0 : tile<ptr<bf16>>
        %41 = make_tensor_view %40, shape = [64, 50257], strides = [50257, 1] : tensor_view<64x50257xbf16, strides=[50257, 1]>
        %42 = make_partition_view %41 : partition_view<tile=(1x1024), padding_value = neg_inf, tensor_view<64x50257xbf16, strides=[50257, 1]>, dim_map=[0, 1]>
        %43, %44 = load_view_tko weak %42[%4, %35] token=%0 : partition_view<tile=(1x1024), padding_value = neg_inf, tensor_view<64x50257xbf16, strides=[50257, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xbf16>, token
        %45 = ftof %43 rounding<nearest_even> : tile<1x1024xbf16> -> tile<1x1024xf32>
        %46 = reshape %45 : tile<1x1024xf32> -> tile<1024xf32>
        %47 = reduce %46 dim=0 identities=[-Infinity : f32] : tile<1024xf32> -> tile<f32> (%48: tile<f32>, %49: tile<f32>) {
          %50 = maxf %48, %49 : tile<f32>
          yield %50 : tile<f32>
        }
        %51 = maxf %36, %47 : tile<f32>
        %52 = subf %36, %51 rounding<nearest_even> : tile<f32>
        %53 = exp %52 : tile<f32>
        %54 = reshape %51 : tile<f32> -> tile<1x1xf32>
        %55 = broadcast %54 : tile<1x1xf32> -> tile<1x1024xf32>
        %56 = subf %45, %55 rounding<nearest_even> : tile<1x1024xf32>
        %57 = exp %56 : tile<1x1024xf32>
        %58 = reshape %57 : tile<1x1024xf32> -> tile<1024xf32>
        %59 = reduce %58 dim=0 identities=[0.0 : f32] : tile<1024xf32> -> tile<f32> (%60: tile<f32>, %61: tile<f32>) {
          %62 = addf %60, %61 rounding<nearest_even> : tile<f32>
          yield %62 : tile<f32>
        }
        %63 = mulf %37, %53 rounding<nearest_even> : tile<f32>
        %64 = addf %63, %59 rounding<nearest_even> : tile<f32>
        %65 = cmpi equal %35, %23, signed : tile<i32> -> tile<i1>
        %66 = if %65 -> (tile<f32>) {
          %67 = constant <i32: 1024> : tile<i32>
          %68 = muli %35, %67 : tile<i32>
          %69 = reshape %68 : tile<i32> -> tile<1x1xi32>
          %70 = broadcast %69 : tile<1x1xi32> -> tile<1x1024xi32>
          %71 = iota : tile<1xi32>
          %72 = reshape %71 : tile<1xi32> -> tile<1x1xi32>
          %73 = broadcast %72 : tile<1x1xi32> -> tile<1x1024xi32>
          %74 = constant <i32: 0> : tile<1x1024xi32>
          %75 = muli %73, %74 : tile<1x1024xi32>
          %76 = addi %70, %75 : tile<1x1024xi32>
          %77 = iota : tile<1024xi32>
          %78 = reshape %77 : tile<1024xi32> -> tile<1x1024xi32>
          %79 = addi %76, %78 : tile<1x1024xi32>
          %80 = reshape %9 : tile<i32> -> tile<1x1xi32>
          %81 = broadcast %80 : tile<1x1xi32> -> tile<1x1024xi32>
          %82 = cmpi equal %79, %81, signed : tile<1x1024xi32> -> tile<1x1024xi1>
          %83 = constant <i32: 50257> : tile<1x1024xi32>
          %84 = cmpi less_than %79, %83, signed : tile<1x1024xi32> -> tile<1x1024xi1>
          %85 = constant <i1: 0> : tile<1x1024xi1>
          %86 = select %82, %84, %85 : tile<1x1024xi1>, tile<1x1024xi1>
          %87 = constant <f32: 0.0> : tile<1x1024xf32>
          %88 = select %86, %45, %87 : tile<1x1024xi1>, tile<1x1024xf32>
          %89 = reshape %88 : tile<1x1024xf32> -> tile<1024xf32>
          %90 = reduce %89 dim=0 identities=[0.0 : f32] : tile<1024xf32> -> tile<f32> (%91: tile<f32>, %92: tile<f32>) {
            %93 = addf %91, %92 rounding<nearest_even> : tile<f32>
            yield %93 : tile<f32>
          }
          yield %90 : tile<f32>
        } else {
          yield %38 : tile<f32>
        }
        %94 = constant <i32: 1024> : tile<i32>
        %95 = muli %35, %94 : tile<i32>
        %96 = reshape %95 : tile<i32> -> tile<1x1xi32>
        %97 = broadcast %96 : tile<1x1xi32> -> tile<1x1024xi32>
        %98 = iota : tile<1xi32>
        %99 = reshape %98 : tile<1xi32> -> tile<1x1xi32>
        %100 = broadcast %99 : tile<1x1xi32> -> tile<1x1024xi32>
        %101 = constant <i32: 0> : tile<1x1024xi32>
        %102 = muli %100, %101 : tile<1x1024xi32>
        %103 = addi %97, %102 : tile<1x1024xi32>
        %104 = iota : tile<1024xi32>
        %105 = reshape %104 : tile<1024xi32> -> tile<1x1024xi32>
        %106 = addi %103, %105 : tile<1x1024xi32>
        %107 = constant <i32: 50257> : tile<1x1024xi32>
        %108 = cmpi less_than %106, %107, signed : tile<1x1024xi32> -> tile<1x1024xi1>
        %109 = constant <f32: 0.0> : tile<1x1024xf32>
        %110 = select %108, %45, %109 : tile<1x1024xi1>, tile<1x1024xf32>
        %111 = reshape %110 : tile<1x1024xf32> -> tile<1024xf32>
        %112 = reduce %111 dim=0 identities=[0.0 : f32] : tile<1024xf32> -> tile<f32> (%113: tile<f32>, %114: tile<f32>) {
          %115 = addf %113, %114 rounding<nearest_even> : tile<f32>
          yield %115 : tile<f32>
        }
        %116 = addf %39, %112 rounding<nearest_even> : tile<f32>
        continue %51, %64, %66, %116 : tile<f32>, tile<f32>, tile<f32>, tile<f32>
      }
      %117 = log %32 : tile<f32>
      %118 = addf %31, %117 rounding<nearest_even> : tile<f32>
      %119 = subf %31, %33 rounding<nearest_even> : tile<f32>
      %120 = addf %119, %117 rounding<nearest_even> : tile<f32>
      %121 = constant <f32: 1.9897724996553734E-5> : tile<f32>
      %122 = mulf %34, %121 rounding<nearest_even> : tile<f32>
      %123 = subf %31, %122 rounding<nearest_even> : tile<f32>
      %124 = addf %123, %117 rounding<nearest_even> : tile<f32>
      %125 = constant <f32: 1.0> : tile<f32>
      %126 = subf %125, %arg5 rounding<nearest_even> : tile<f32>
      %127 = mulf %126, %120 rounding<nearest_even> : tile<f32>
      %128 = mulf %arg5, %124 rounding<nearest_even> : tile<f32>
      %129 = addf %127, %128 rounding<nearest_even> : tile<f32>
      %130 = reshape %129 : tile<f32> -> tile<1xf32>
      %131 = broadcast %130 : tile<1xf32> -> tile<1xf32>
      %132 = assume div_by<16>, %arg2 : tile<ptr<f32>>
      %133 = make_tensor_view %132, shape = [64], strides = [1] : tensor_view<64xf32, strides=[1]>
      %134 = make_partition_view %133 : partition_view<tile=(1), padding_value = zero, tensor_view<64xf32, strides=[1]>, dim_map=[0]>
      %135 = store_view_tko weak %131, %134[%4] token=%0 : tile<1xf32>, partition_view<tile=(1), padding_value = zero, tensor_view<64xf32, strides=[1]>, dim_map=[0]>, tile<i32> -> token
      %136 = reshape %118 : tile<f32> -> tile<1xf32>
      %137 = broadcast %136 : tile<1xf32> -> tile<1xf32>
      %138 = assume div_by<16>, %arg3 : tile<ptr<f32>>
      %139 = make_tensor_view %138, shape = [64], strides = [1] : tensor_view<64xf32, strides=[1]>
      %140 = make_partition_view %139 : partition_view<tile=(1), padding_value = zero, tensor_view<64xf32, strides=[1]>, dim_map=[0]>
      %141 = store_view_tko weak %137, %140[%4] token=%135 : tile<1xf32>, partition_view<tile=(1), padding_value = zero, tensor_view<64xf32, strides=[1]>, dim_map=[0]>, tile<i32> -> token
      yield %141 : token
    }
    return
  }
}
